@[has_globals]
module store

import cxstore
import crypto.sha256
import hash
import hash.crc32
import os
import sync.stdatomic
import time

// The stack filter (store.md §10.1 "The stack filter"; cx-platform-store#26,
// owner decisions 107 (a) and 112 (a)). Levels that reached the merge cap
// never merge again, so the stack keeps one more of them per cap of history
// and a key no level holds paid one probe per capped level (79 at 10,000,000
// rows). One Bloom filter over every capped level's doc keys, alias names and
// removals (one over the lineage's capped segments' stream keys) is probed
// once before the covered levels. It is the refs images' blocked form — 10
// bits a key, 7 probes in one 512-bit block — sized for twice the capped
// records at its build; when its keys pass that, a background job builds one
// twice the size (SfiltJob) and a later adopt swaps it in.
// Bits are only added: a key a merge drops stays set until the next rebuild,
// and a reader on an older stack stays correct. The image beside the levels
// (CXSFLT01) is derived, never authority: used at open when its digest names
// a prefix of the capped levels, else rebuilt from the levels.
// P24X step 1 READ (cx-private#2037): an adopt's filter work by part, us
// (the ckpt-adopt trace line; reset by each adopt): 0 renew, 1 doubling take,
// 2 cover, 3 levels covered, 4 job start, 5 recover + view, 6 write start,
// 8 lin renew, 9 lin cover, 10 lin segments covered, 11 lin rest;
// P26X (cx-private#2037): 12 refs key hashes the covers computed, 13 lin key
// hashes, 14 levels / segments a checkpoint job's prepared sub-table gave
// (attached), 15 prepared levels that fell back to the cover
__global (
	g_sfa [16]u64
)

fn sfa(k int, t u64) u64 {
	n := time.sys_mono_now()
	g_sfa[k] += (n - t) / 1000
	return n
}

const sfilt_magic = 'CXSFLT01'
const sfilt_crc_block = 4096
const cxpack_sfilt_prefix = '.cxpack-refs-sfilt-'
const cxpack_lin_sfilt_prefix = '.cxpack-lin-sfilt-'
const sfilt_head = 8 + 3 * 8 + 32

@[heap]
struct StackFilter {
mut:
	words    []u64
	nb       u64 // 512-bit blocks
	nkeys    int
	capacity int
	covered  []string // the capped images it covers, oldest first
	cov      map[string]bool
	rebuilt  bool // built from the levels at open (no usable image)
	written  int  // covered.len at the last image write
	fresh    int  // names covered since the last image write
	wdg      []u8 // the digest of the names the last image records (cx-private#2037)
	gen      int  // the last image's generation
	job      &SfiltJob = unsafe { nil } // the doubling build, while it runs or waits
	wb       &SfiltWords = unsafe { nil } // the words' memory, outside the collector's heap
	kdir     string // CX_2037_SFOPEN: where a newly covered level's key file lands ('' none)
	kpre     string
	// the precise table in place of the words (CX_2037_SFPREC=1; P8X,
	// store_stack_filter_prec.v); nil = the Bloom
	pt  &SfpTable = unsafe { nil }
	ord u64 // the order the next covered level's slot takes (pt)
}

// SfiltWords — a filter's words, held outside the collector's heap
// (cx-platform-store#26; store.md §10.1 Memory). On the heap they counted
// twice: the collector's goal is the live set plus as much again, so 67 MB of
// words at 10,000,000 rows raised the goal by 134 MB. The memory is zeroed
// pages of their own (sfilt_mem_alloc: an anonymous mapping), returned to the
// system when the last holder lets go: the filter (until a doubling build
// replaces it at an adopt, or the store's last handle closes), and a
// background image write that encodes the words after the adopt returns.
// From calloc they went back with free, and the allocator kept freed blocks
// of this size for reuse, resident (39 MB of freed words at 10,000,000 rows).
fn C.atomic_fetch_add_u64(voidptr, u64) u64
fn C.atomic_fetch_sub_u64(voidptr, u64) u64

@[heap]
struct SfiltWords {
mut:
	ptr  voidptr
	len  usize // bytes
	refs u64   // atomic: the holders
}

fn sfilt_words_alloc(n int) (&SfiltWords, []u64) {
	nbytes := usize(if n > 0 { n } else { 1 }) * 8
	p := sfilt_mem_alloc(nbytes)
	if isnil(p) {
		panic("cx store: the stack filter's ${nbytes} bytes of words could not be allocated")
	}
	mut w := []u64{}
	unsafe {
		w.data = p
		w.len = n
		w.cap = n
		w.flags = .nofree
	}
	return &SfiltWords{
		ptr:  p
		len:  nbytes
		refs: 1
	}, w
}

fn sfilt_words_acquire(wb &SfiltWords) {
	if wb != unsafe { nil } {
		C.atomic_fetch_add_u64(voidptr(&wb.refs), 1)
	}
}

fn sfilt_words_drop(wb &SfiltWords) {
	if wb == unsafe { nil } {
		return
	}
	if C.atomic_fetch_sub_u64(voidptr(&wb.refs), 1) == 1 {
		sfilt_mem_free(wb.ptr, wb.len)
	}
}

// sfilt_words_release — the filter lets go of its words (it answers 'maybe'
// for every key from then on: no words, no blocks). The caller holds the
// op-lock, and no stack a reader can reach carries the filter any more.
fn sfilt_words_release(mut f StackFilter) {
	if f.pt != unsafe { nil } {
		mut pt := f.pt
		f.pt = unsafe { nil }
		sfp_release(mut pt)
	}
	wb := f.wb
	f.wb = unsafe { nil }
	f.words = []u64{}
	f.nb = 0
	sfilt_words_drop(wb)
}


// SfiltJob — the doubling rebuild as a background job (store.md §10.1
// Sizing, Several writers): it builds from a snapshot of the capped levels
// (refs) or segments (lineage), never under the op-lock; the adopt that finds
// it done inserts every level capped since the snapshot, then swaps. The
// snapshot's images stay mapped while it runs (sfilt_job_release).
@[heap]
struct SfiltJob {
mut:
	done u64 // stdatomic: 1 once `out` is set
	out  &StackFilter = unsafe { nil }
	refs []&ColdRefs
	segs []&LinCold
}

fn sfilt_job_run(mut j SfiltJob, names []string) {
	j.out = if j.segs.len > 0 { sfilt_build_lin(j.segs, names) } else { sfilt_build(j.refs, names) }
	stdatomic.store_u64(&j.done, 1)
	C.atomic_fetch_sub_u64(voidptr(&g_sfopen.bg), 1)
}

// a running job is background work of the filter like an image or key-file
// write: g_sfopen.bg counts it, so sfilt_bg_wait() returns only once it is
// done (cx-platform-store#187: a job left by the adopts before a reopen
// walked levels, and counted them, after the wait)
fn sfilt_job_start(mut f StackFilter, refs []&ColdRefs, segs []&LinCold, names []string) {
	mut j := &SfiltJob{
		refs: refs.clone()
		segs: segs.clone()
	}
	f.job = j
	C.atomic_fetch_add_u64(voidptr(&g_sfopen.bg), 1)
	spawn sfilt_job_run(mut j, names.clone())
}

fn sfilt_job_done(j &SfiltJob) bool {
	return j != unsafe { nil } && stdatomic.load_u64(&j.done) != 0
}

fn sfilt_job_wait(j &SfiltJob) {
	if j == unsafe { nil } {
		return
	}
	for stdatomic.load_u64(&j.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
}

// sfilt_job_release — an image about to be unmapped that a running doubling
// build reads waits for the build to end.
fn sfilt_job_release(f &StackFilter, img voidptr) {
	if f == unsafe { nil } || f.job == unsafe { nil } {
		return
	}
	j := f.job
	if j.refs.any(voidptr(it) == img) || j.segs.any(voidptr(it) == img) {
		sfilt_job_wait(j)
	}
}

// sfilt_take_job — the finished doubling build, with the generation of the
// filter it replaces; nil while none is done.
fn sfilt_take_job(mut f StackFilter) &StackFilter {
	if !sfilt_job_done(f.job) {
		return unsafe { nil }
	}
	mut nf := f.job.out
	f.job = unsafe { nil }
	nf.gen = f.gen
	return nf
}

// ColdStats counts a stack's lookup work (tests switch it on with stats_reset).
struct ColdStats {
mut:
	sfilt_probes int // stack filter probes
	level_reads  int // levels a lookup consulted (their own filter, then a search)
	capped_reads int // of those, levels the stack filter covers
}

fn sfilt_new(capacity int) &StackFilter {
	cp := if capacity < 64 { 64 } else { capacity }
	if sfp_switch() {
		// the callers size for twice the keys: the table takes the keys and a
		// sixteenth more; later levels go to sub-tables of their own, and the
		// rebuild is due on dead slots, not on a count (sfp_rebuild_due)
		return &StackFilter{
			pt:       sfp_new(cp / 2 + cp / 32)
			capacity: max_int
		}
	}
	nb := (u64(cp) * cold_filter_bits_per_key + 511) / 512
	wb, words := sfilt_words_alloc(int(nb * 8))
	return &StackFilter{
		words:    words
		wb:       wb
		nb:       nb
		capacity: cp
	}
}

fn (mut f StackFilter) add(h u64) {
	if f.pt != unsafe { nil } {
		mut pt := f.pt
		pt.add(h)
		f.nkeys++
		return
	}
	if f.nb == 0 {
		return
	}
	base := int(((h >> 32) * f.nb) >> 32) * 8
	g := h * cold_filter_mix
	for i in 0 .. cold_filter_probes {
		bit := (g >> (9 * u64(i))) & 511
		f.words[base + int(bit >> 6)] |= u64(1) << (bit & 63)
	}
	f.nkeys++
}

// sfilt_has answers false only for a key no covered image holds or removes.
fn sfilt_has(f &StackFilter, h u64) bool {
	if f.nb == 0 || f.pt != unsafe { nil } {
		return true
	}
	base := int(((h >> 32) * f.nb) >> 32) * 8
	g := h * cold_filter_mix
	for i in 0 .. cold_filter_probes {
		bit := (g >> (9 * u64(i))) & 511
		if f.words[base + int(bit >> 6)] & (u64(1) << (bit & 63)) == 0 {
			return false
		}
	}
	return true
}

// begin — the precise table opens the slot of `name` at f.ord before its keys
fn (mut f StackFilter) begin(name string) {
	if f.pt != unsafe { nil } {
		mut pt := f.pt
		pt.begin_slot(name, f.ord)
	}
}

fn (mut f StackFilter) cover(name string, hashes []u64) {
	f.begin(name)
	for h in hashes {
		f.add(h)
	}
	f.mark(name)
}

fn (mut f StackFilter) mark(name string) {
	f.covered << name
	f.cov[name] = true
	f.fresh++
}

// recover_names — the names the filter records are the stack's capped
// levels it covers, in stack order (cx-private#2037): a capped level still
// merges while its group stays under the cap, and a name kept after its
// level left made the image's digest name no prefix of the capped levels at
// the next open, which then rebuilt the filter from every capped level. The
// merged-away level's bits stay (a superset, never a false negative).
fn (mut f StackFilter) recover_names(names []string) {
	mut out := []string{cap: names.len}
	for nm in names {
		if nm in f.cov {
			out << nm
		}
	}
	f.covered = out
}

// sfilt_close_due — a clean close writes the filter when the names it records
// are not the ones its last image records (a merge can drop a covered level
// and a new one cap at the same count; cx-private#2037).
fn sfilt_close_due(f &StackFilter) bool {
	return f.fresh > 0 || sfilt_names_digest(f.covered) != f.wdg
}

// The key walk (store.md §10.1 Sizing; cx-platform-store#26, "Peak RSS is
// bounded by the batch size, not N"). A capped level is never read whole
// again, so its own mapping keeps resident only the pages its lookups touch;
// a walk over every key through that mapping would keep the whole level
// resident for the level's life (at 10,000,000 rows, most of a gigabyte).
// The walk reads the level through a mapping of its own (walk_view),
// unmapped when it ends, and hashes each key where it lies: no copy of a
// key, and the keys go straight into the filter.

// walk_view — the level over a mapping of its own for a walk (the level
// itself when it is in memory or its file does not map).
fn (c &ColdRefs) walk_view() &ColdRefs {
	if c.raw != unsafe { nil } {
		return unsafe { c }
	}
	v := c.im.walk_view()
	if voidptr(v) == voidptr(c.im) {
		return unsafe { c }
	}
	return &ColdRefs{
		...*c
		im: v
	}
}

// scan_view — the level as a whole-image reader reads it: a cached one
// over a mapping of its own (walk_view), any other as it is (cx-private#2037 M1)
fn (c &ColdRefs) scan_view() &ColdRefs {
	if c.raw != unsafe { nil } {
		return unsafe { c }
	}
	return if c.im.cached { c.walk_view() } else { unsafe { c } }
}

// scan_view — the stack with its cached levels over mappings of their own,
// for a merge that reads them whole; scan_end drops them
fn (s &ColdStack) scan_view() &ColdStack {
	if !s.levels.any(it.raw == unsafe { nil } && it.im.cached) {
		return unsafe { s }
	}
	// the READ (design-private2037q 19:11): levels viewed at once, their bytes
	mut nv := 0
	mut nb := i64(0)
	for l in s.levels {
		if l.raw == unsafe { nil } && l.im.cached {
			nv++
			nb += i64(l.im.body)
		}
	}
	cold_note_scan(nv, nb)
	return &ColdStack{
		...*s
		levels: s.levels.map(it.scan_view())
	}
}

fn (v &ColdStack) scan_end(s &ColdStack) {
	if voidptr(v) == voidptr(s) {
		return
	}
	for i, l in v.levels {
		l.walk_end(s.levels[i])
	}
}

fn (v &ColdRefs) walk_end(c &ColdRefs) {
	if v.raw != unsafe { nil } {
		return
	}
	if voidptr(v) != voidptr(c) {
		v.im.walk_end(c.im)
	}
}

// k16_hash — the filter hash of the u16-length key field at `at`, read in
// place: an address as its digest, as the level's own filter (cold_key_hash).
fn (c &ColdRefs) k16_hash(at int) u64 {
	l := c.im.u16(at)
	if c.im.cached {
		// read where it lies in a stack copy (a scan view's buffer or the
		// thread's scratch behind it): no heap copy of the key (M1 (C))
		mut t := [cold_stack_key]u8{}
		if c.v5 && l == cold_k16_digest {
			k := c.im.span(at + 2, 32, &t[0])
			return hash.wyhash_c(k.data, 32, cold_filter_seed)
		}
		k := c.im.span(at + 2, l, &t[0])
		ks := unsafe { tos(k.data, l) }
		if kd := cxstore.address_digest(ks) {
			return cold_key_hash(ks, kd)
		}
		return hash.wyhash_c(k.data, u64(l), cold_filter_seed)
	}
	if c.v5 && l == cold_k16_digest {
		c.im.ensure(at + 2, 32)
		return hash.wyhash_c(unsafe { &u8(c.im.data.data) + at + 2 }, 32, cold_filter_seed)
	}
	c.im.ensure(at + 2, l)
	k := unsafe { tos(&u8(c.im.data.data) + at + 2, l) }
	if kd := cxstore.address_digest(k) {
		return cold_key_hash(k, kd)
	}
	return hash.wyhash_c(k.str, u64(l), cold_filter_seed)
}

// name_hash_at — cold_name_hash of the u32-length name at `at` (its high bit
// a flag), read in place.
fn (im &ColdImage) name_hash_at(at int) u64 {
	nl := im.u32(at) & 0x7fffffff
	if im.cached {
		mut t := [cold_stack_key]u8{}
		k := im.span(at + 4, nl, &t[0])
		return hash.wyhash_c(k.data, u64(nl), cold_filter_seed)
	}
	im.ensure(at + 4, nl)
	return hash.wyhash_c(unsafe { &u8(im.data.data) + at + 4 }, u64(nl), cold_filter_seed)
}

// cover_refs sets every key a refs level answers for: its doc keys, its alias
// names, the docs and aliases it removes.
fn (mut f StackFilter) cover_refs(name string, c &ColdRefs) {
	f.begin(name)
	v := c.walk_view()
	for i in 0 .. v.ndocs {
		f.add(v.k16_hash(v.doc_sorted_rec(i) + 1))
	}
	for i in 0 .. v.nalias {
		f.add(v.im.name_hash_at(v.alias_sorted_rec(i)))
	}
	for i in 0 .. v.ndd {
		f.add(v.k16_hash(int(v.im.u64(v.ddi + 8 * i))))
	}
	for i in 0 .. v.nda {
		f.add(v.im.name_hash_at(int(v.im.u64(v.dai + 8 * i))))
	}
	sfp_count_scans(v.ndocs + v.nalias + v.ndd + v.nda)
	v.walk_end(c)
	f.mark(name)
}

// sfilt_refs_hashes — the same keys as a list (the open's rebuild).
fn sfilt_refs_hashes(c &ColdRefs) []u64 {
	v := c.walk_view()
	mut out := []u64{cap: c.size()}
	for i in 0 .. v.ndocs {
		out << v.k16_hash(v.doc_sorted_rec(i) + 1)
	}
	for i in 0 .. v.nalias {
		out << v.im.name_hash_at(v.alias_sorted_rec(i))
	}
	for i in 0 .. v.ndd {
		out << v.k16_hash(int(v.im.u64(v.ddi + 8 * i)))
	}
	for i in 0 .. v.nda {
		out << v.im.name_hash_at(int(v.im.u64(v.dai + 8 * i)))
	}
	sfp_count_scans(out.len)
	v.walk_end(c)
	return out
}

// a lineage segment over a mapping of its own for a walk over its stream heads
fn (c &LinCold) walk_view() &LinCold {
	v := c.im.walk_view()
	if voidptr(v) == voidptr(c.im) {
		return unsafe { c }
	}
	return &LinCold{
		im:     v
		nacts:  c.nacts
		nheads: c.nheads
		ai:     c.ai
		hi:     c.hi
		v2:     c.v2
		v3:     c.v3
		fo:     c.fo
		v5:     c.v5
		hstr:   c.hstr
		hoff:   c.hoff
		kx:     c.kx
		hpo:    c.hpo
	}
}

// scan_view — the segment as a whole-image reader reads it: a cached one
// over a mapping of its own (walk_view), any other as it is (cx-private#2037 M1)
fn (c &LinCold) scan_view() &LinCold {
	if !c.im.cached {
		return unsafe { c }
	}
	// the whole segment (an older image's plane numbering too), over the view
	return &LinCold{
		...*c
		im: c.im.walk_view()
	}
}

fn (v &LinCold) walk_end(c &LinCold) {
	if voidptr(v) != voidptr(c) {
		v.im.walk_end(c.im)
	}
}

// cover_lin sets every stream key a lineage segment holds a head for.
fn (mut f StackFilter) cover_lin(name string, c &LinCold) {
	f.begin(name)
	v := c.walk_view()
	for i in 0 .. v.nheads {
		f.add(v.im.name_hash_at(v.head_rec(i)))
	}
	sfp_count_scans(v.nheads)
	v.walk_end(c)
	f.mark(name)
}

fn sfilt_lin_hashes(c &LinCold) []u64 {
	v := c.walk_view()
	mut out := []u64{cap: c.nheads}
	for i in 0 .. v.nheads {
		out << v.im.name_hash_at(v.head_rec(i))
	}
	sfp_count_scans(v.nheads)
	v.walk_end(c)
	return out
}

// sfilt_build — a filter over `levels` (refs images), sized for twice their
// records.
fn sfilt_build(levels []&ColdRefs, names []string) &StackFilter {
	mut n := 0
	for l in levels {
		n += l.size()
	}
	mut f := sfilt_new(2 * n)
	for i, l in levels {
		f.ord = u64(i + 1) * sfp_gap
		f.cover_refs(names[i], l)
	}
	return f
}

fn sfilt_build_lin(segs []&LinCold, names []string) &StackFilter {
	mut n := 0
	for s in segs {
		n += s.nheads
	}
	mut f := sfilt_new(2 * n)
	for i, s in segs {
		f.ord = u64(i + 1) * sfp_gap
		f.cover_lin(names[i], s)
	}
	return f
}

fn sfilt_names_digest(names []string) []u8 {
	return sha256.sum(names.join('\n').bytes())
}

// sfilt_encode — the image: the magic; the bit count, the key count and the
// capacity; the digest of the covered image names in order; the words; a
// CRC-32 per 4 KiB block of the words; a trailer CRC over all before it.
fn sfilt_encode(f &StackFilter) []u8 {
	mut b := []u8{cap: sfilt_head + f.words.len * 8 + (f.words.len * 8 / sfilt_crc_block + 1) * 4 + 4}
	b << sfilt_magic.bytes()
	cold_put_u64(mut b, i64(f.nb * 512))
	cold_put_u64(mut b, i64(f.nkeys))
	cold_put_u64(mut b, i64(f.capacity))
	b << sfilt_names_digest(f.covered)
	wstart := b.len
	for w in f.words {
		cold_put_u64(mut b, i64(w))
	}
	wend := b.len
	for at := wstart; at < wend; at += sfilt_crc_block {
		e := if at + sfilt_crc_block < wend { at + sfilt_crc_block } else { wend }
		sfilt_put_u32(mut b, crc32.sum(b[at..e]))
	}
	sfilt_put_u32(mut b, crc32.sum(b))
	return b
}

fn sfilt_put_u32(mut b []u8, v u32) {
	b << u8(v)
	b << u8(v >> 8)
	b << u8(v >> 16)
	b << u8(v >> 24)
}

fn sfilt_u32(d []u8, at int) u32 {
	return u32(d[at]) | (u32(d[at + 1]) << 8) | (u32(d[at + 2]) << 16) | (u32(d[at + 3]) << 24)
}

// sfilt_decode answers the filter an image holds when it is whole and its
// digest names a prefix of `capped` (covered = that prefix), else none: the
// caller rebuilds from the levels.
fn sfilt_decode(img []u8, capped []string) ?&StackFilter {
	if img.len < sfilt_head + 4 || img[..8].bytestr() != sfilt_magic {
		return none
	}
	bits := u64(cold_u64(img, 8))
	nkeys := int(cold_u64(img, 16))
	capacity := int(cold_u64(img, 24))
	if bits == 0 || bits % 512 != 0 || bits / 8 > u64(img.len) || nkeys < 0 || capacity <= 0 {
		return none
	}
	nw := int(bits / 64)
	wstart := sfilt_head
	wend := wstart + nw * 8
	nblk := (nw * 8 + sfilt_crc_block - 1) / sfilt_crc_block
	if img.len != wend + nblk * 4 + 4 {
		return none
	}
	if crc32.sum(img[..img.len - 4]) != sfilt_u32(img, img.len - 4) {
		return none
	}
	for k in 0 .. nblk {
		at := wstart + k * sfilt_crc_block
		e := if at + sfilt_crc_block < wend { at + sfilt_crc_block } else { wend }
		if crc32.sum(img[at..e]) != sfilt_u32(img, wend + 4 * k) {
			return none
		}
	}
	dg := img[32..64]
	mut n := capped.len
	for n > 0 && sfilt_names_digest(capped[..n]) != dg {
		n--
	}
	if n == 0 {
		return none
	}
	wb, words := sfilt_words_alloc(nw)
	mut f := &StackFilter{
		words:    words
		wb:       wb
		nb:       bits / 512
		nkeys:    nkeys
		capacity: capacity
	}
	for i in 0 .. nw {
		f.words[i] = u64(cold_u64(img, wstart + 8 * i))
	}
	for nm in capped[..n] {
		f.covered << nm
		f.cov[nm] = true
	}
	f.wdg = dg.clone()
	return f
}

// sfilt_newest answers the newest image under `prefix` in `dir` and its
// generation.
fn sfilt_newest(dir string, prefix string) (string, int) {
	mut best := ''
	mut gen := 0
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(prefix) && !e.contains('.tmp') {
			g := sfilt_gen_of(e[prefix.len..])
			if g > gen {
				gen = g
				best = e
			}
		}
	}
	return best, gen
}

// sfilt_open_at — the filter over the capped images `capped` at open: the
// newest image when its digest names a prefix of them (the keys of the later
// capped images inserted now), else one rebuilt from them.
fn sfilt_open_at(dir string, prefix string, capped []string, hashes fn (int) []u64) &StackFilter {
	mut ss := sfopen_st()
	ss.opens++
	name, gen := sfilt_newest(dir, prefix)
	if name != '' {
		img := os.read_bytes(os.join_path(dir, name)) or { []u8{} }
		ss.heap_img += u64(img.len)
		if mut f := sfilt_decode(img, capped) {
			ss.images++
			f.gen = gen
			f.written = f.covered.len
			for i in f.covered.len .. capped.len {
				hs := hashes(i)
				sfopen_walked(hs.len, u64(hs.len) * 8)
				f.cover(capped[i], hs)
			}
			if f.nkeys <= f.capacity {
				return f
			}
			ss.overcap++
		} else {
			ss.rejects++
		}
	}
	ss.rebuilds++
	mut n := 0
	mut all := [][]u64{}
	for i in 0 .. capped.len {
		hs := hashes(i)
		n += hs.len
		all << hs
		sfopen_walked(hs.len, u64(n) * 8)
	}
	mut f := sfilt_new(2 * n)
	for i, hs in all {
		f.ord = u64(i + 1) * sfp_gap
		f.cover(capped[i], hs)
	}
	f.rebuilt = true
	f.gen = gen
	return f
}

// SfOpenStats — what the opens of the stack filters did (cx-private#2037 P4X):
// images used, rejected (digest names no prefix, or not whole) and decoded
// past their capacity; rebuilds; keys hashed by walking a level's records;
// the most bytes of key hashes held at once (the rebuild kept every capped
// level's hashes in one list before it created the filter: 8 B a key, 282 MB
// live at 10,000,000 aggregates) and the image bytes read onto the
// collector's heap. One open at a time in a process is the case it counts.
@[heap]
struct SfOpenStats {
mut:
	on       bool = true // CX_2037_SFOPEN (read once, at the first open; =0: the base open)
	bg       u64 // atomic: background filter writes and rebuild jobs in flight (sfilt_bg_wait waits on them)
	opens    u64
	images   u64
	rejects  u64
	overcap  u64
	rebuilds u64
	kfiles   u64 // levels covered from their key file (no walk)
	walked   u64 // keys hashed from the levels' records
	held_max u64 // bytes of key hashes held at once
	heap_img u64 // image bytes read onto the collector's heap
}

const g_sfopen = &SfOpenStats{
	on: os.getenv('CX_2037_SFOPEN') != '0'
}

// CX_SFOPEN_STATS=1: each open of a stack filter prints its counters (a read, no behaviour)
const sfopen_trace = os.getenv('CX_SFOPEN_STATS') != ''

fn sfopen_st() &SfOpenStats {
	return unsafe { g_sfopen }
}

fn sfopen_stats_reset() {
	mut s := sfopen_st()
	bg := s.bg
	on := s.on
	unsafe {
		*s = SfOpenStats{
			on: on
			bg: bg
		}
	}
}

fn sfopen_walked(keys int, held u64) {
	mut s := sfopen_st()
	s.walked += u64(keys)
	if held > s.held_max {
		s.held_max = held
	}
}

fn sfopen_stats_line() string {
	s := *sfopen_st()
	return 'sfopen opens=${s.opens} images=${s.images} rejects=${s.rejects} overcap=${s.overcap} rebuilds=${s.rebuilds} kfiles=${s.kfiles} walked=${s.walked} held_max=${s.held_max} heap_img=${s.heap_img}'
}

fn sfilt_open(root string, capped []string, levels []&ColdRefs) &StackFilter {
	return sfilt_open_at(root, cxpack_sfilt_prefix, capped, fn [levels] (i int) []u64 {
		return sfilt_refs_hashes(levels[i])
	})
}

// sfilt_write lands the image under the next generation (temp, rename) and
// removes the older ones. Derived: no device flush, and a failure only means
// the next open rebuilds.
fn sfilt_write(mut f StackFilter, dir string, prefix string) {
	if f.pt != unsafe { nil } {
		if sfs_switch() {
			sfs_write(mut f, dir, prefix)
		}
		return
	}
	f.gen++
	f.written = f.covered.len
	f.fresh = 0
	f.wdg = sfilt_names_digest(f.covered)
	sfilt_write_image(f, dir, prefix, f.gen)
}

// sfilt_write_bg — the background job's write: the covered names are taken
// now, the words when the job encodes them. Bits are only added, so the
// words then hold at least every key of those names; an image whose words
// carry a newer level's bits is still exact for the names it records.
fn sfilt_write_bg(mut f StackFilter, dir string, prefix string) {
	if f.pt != unsafe { nil } {
		if sfs_switch() {
			sfs_write_bg(mut f, dir, prefix)
		}
		return
	}
	f.gen++
	f.written = f.covered.len
	f.fresh = 0
	f.wdg = sfilt_names_digest(f.covered)
	snap := &StackFilter{
		words:    f.words
		wb:       f.wb
		nb:       f.nb
		nkeys:    f.nkeys
		capacity: f.capacity
		covered:  f.covered.clone()
	}
	gen := f.gen
	// the write holds the words until it has encoded them (SfiltWords)
	sfilt_words_acquire(snap.wb)
	C.atomic_fetch_add_u64(voidptr(&g_sfopen.bg), 1)
	spawn fn (snap &StackFilter, dir string, prefix string, gen int) {
		sfilt_write_image(snap, dir, prefix, gen)
		sfilt_words_drop(snap.wb)
		C.atomic_fetch_sub_u64(voidptr(&g_sfopen.bg), 1)
	}(snap, dir, prefix, gen)
}

fn sfilt_bg_wait() {
	for stdatomic.load_u64(&g_sfopen.bg) != 0 {
		time.sleep(1 * time.millisecond)
	}
}

// sfilt_gen_of — the generation a name's tail starts with ('00000003' or
// '00000003.tmp.<pid>' -> 3).
fn sfilt_gen_of(tail string) int {
	mut g := 0
	for c in tail {
		if c < `0` || c > `9` {
			break
		}
		g = g * 10 + int(c - `0`)
	}
	return g
}

// sfilt_write_image lands the image of `f` under generation `gen` (temp,
// rename) and removes the older ones.
fn sfilt_write_image(f &StackFilter, dir string, prefix string, gen int) {
	path := os.join_path(dir, prefix + '${gen:08}')
	tmp := path + '.tmp.${os.getpid()}'
	sfilt_stream(f, tmp) or {
		os.rm(tmp) or {}
		return
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return
	}
	// the older images and temps go; a newer one written meanwhile stays
	kp := prefix + sfilt_keys_tag
	mut cov := map[string]bool{}
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(kp) {
			// a level's key file (CX_2037_SFOPEN) goes once an image covers
			// its level, or its level is gone; one being written stays
			if e.contains('.tmp') {
				continue
			}
			if cov.len == 0 {
				for nm in f.covered {
					cov[nm] = true
				}
			}
			lvl := e[kp.len..]
			if lvl in cov || !os.exists(os.join_path(dir, lvl)) {
				os.rm(os.join_path(dir, e)) or {}
			}
			continue
		}
		if e.starts_with(prefix) && !e.starts_with(prefix + sfs_tag)
			&& sfilt_gen_of(e[prefix.len..]) < gen {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
}

// sfilt_stream writes the image of `f` to `path` sixteen CRC blocks at a
// time (store.md §10.1 On disk): the bytes sfilt_encode answers, never the
// whole image in memory beside the words (cx-platform-store#26: a copy per
// write was the filter's size again, each time the capped levels grew).
fn sfilt_stream(f &StackFilter, path string) ! {
	mut out := os.create(path)!
	defer {
		out.close()
	}
	ieee := crc32.new(crc32.ieee)
	mut head := []u8{cap: sfilt_head}
	head << sfilt_magic.bytes()
	cold_put_u64(mut head, i64(f.nb * 512))
	cold_put_u64(mut head, i64(f.nkeys))
	cold_put_u64(mut head, i64(f.capacity))
	head << sfilt_names_digest(f.covered)
	out.write(head)!
	mut total := ieee.update(0, head)
	per := sfilt_crc_block / 8 // words a CRC block
	chunk := 16 * per
	nw := f.words.len
	mut crcs := []u8{cap: ((nw * 8 + sfilt_crc_block - 1) / sfilt_crc_block) * 4}
	mut buf := []u8{len: chunk * 8}
	for at := 0; at < nw; at += chunk {
		e := if at + chunk < nw { at + chunk } else { nw }
		for i in at .. e {
			cold_set_u64(mut buf, (i - at) * 8, i64(f.words[i]))
		}
		n := (e - at) * 8
		for b := 0; b < n; b += sfilt_crc_block {
			be := if b + sfilt_crc_block < n { b + sfilt_crc_block } else { n }
			sfilt_put_u32(mut crcs, crc32.sum(buf[b..be]))
		}
		total = ieee.update(total, buf[..n])
		out.write(buf[..n])!
	}
	out.write(crcs)!
	total = ieee.update(total, crcs)
	mut tr := []u8{cap: 4}
	sfilt_put_u32(mut tr, total)
	out.write(tr)!
}

// sfilt_write_due — the images capped since the last write pass a quarter
// of those it covers (or none was written).
fn sfilt_write_due(f &StackFilter) bool {
	if f.pt != unsafe { nil } && sfs_switch() {
		// P18X-REGROW: one write at a time; due also on the in-memory keys
		if f.pt.swap != unsafe { nil } {
			return false
		}
		if f.pt.stored > 0 && sfs_mem_due(f.pt) {
			return true
		}
	}
	return f.fresh > 0 && (f.written == 0 || 4 * f.fresh >= f.written)
}

// ── the refs stack ────────────────────────────────────────────────────────

fn (s &ColdStack) capped_idx(cap int) []int {
	mut out := []int{}
	if cap <= 0 {
		return out
	}
	for i, l in s.levels {
		if 2 * l.size() >= cap && l.raw == unsafe { nil } {
			out << i
		}
	}
	return out
}

// sfilt_cover makes the stack's filter cover its capped levels: the filter it
// carries (shared with the stack before it) gets each newly capped level's
// keys; past its capacity, or with none, it is built from the capped levels.
fn (mut s ColdStack) sfilt_cover(cap int) {
	idx := s.capped_idx(cap)
	// P26X: the filter part the checkpoint job prepared off the lock
	prep := s.prep
	s.prep = unsafe { nil }
	defer {
		sfprep_drop(prep)
	}
	if s.sfilt == unsafe { nil } {
		if idx.len == 0 {
			s.cov = []bool{len: s.levels.len}
			return
		}
		w := sfprep_whole(prep, idx.map(s.names[it]), 0)
		if w != unsafe { nil } {
			s.sfilt = w
		} else {
			s.sfilt = sfilt_build(idx.map(s.levels[it]), idx.map(s.names[it]))
			g_sfa[12] += u64(s.sfilt.nkeys)
		}
	} else {
		mut f := s.sfilt
		mut tq := time.sys_mono_now()
		// a finished doubling build first takes every level capped since its
		// snapshot, then replaces the filter
		mut nf := sfilt_take_job(mut f)
		if nf != unsafe { nil } {
			nf.kdir = f.kdir
			nf.kpre = f.kpre
			s.sfilt = nf
			// the filter it replaces lets go of its words (SfiltWords): no
			// stack a reader reaches carries it once this adopt is published
			sfilt_words_release(mut f)
			f = nf
		}
		if f.pt != unsafe { nil } && f.pt.swap != unsafe { nil } {
			mut pt := f.pt
			sfs_swap_take(mut pt)
		}
		tq = sfa(1, tq)
		sfprep_attach(mut f, s.names, prep, nf != unsafe { nil }, 0)
		// bits only added: past its capacity the filter still takes the newly
		// capped levels (more false positives, never a false negative) while
		// a background job builds one twice the size from them
		for i in idx {
			if s.names[i] !in f.cov {
				k0 := f.nkeys
				sfp_next_order(mut f, s.names, i)
				if f.kdir != '' && f.pt != unsafe { nil } && sfs_switch()
					&& sfs_keys_cover(mut f, s.names[i], s.sums[i], s.levels[i].size()) {
					// P18X: a level its key file names (a clean close's last
					// levels, after the last stored table) is not walked
				} else if hj := sfprep_hs_of(prep, s.names[i]) {
					// M3: hashed by the job, placed here
					f.cover(s.names[i], hj)
					if f.kdir != '' {
						sfilt_keys_write_bg(f.kdir, f.kpre, s.names[i], s.sums[i], hj)
					}
				} else if f.kdir != '' {
					hs := sfilt_refs_hashes(s.levels[i])
					g_adopt_khash += u64(hs.len)
					f.cover(s.names[i], hs)
					sfilt_keys_write_bg(f.kdir, f.kpre, s.names[i], s.sums[i], hs)
				} else {
					f.cover_refs(s.names[i], s.levels[i])
					g_adopt_khash += u64(f.nkeys - k0)
				}
				g_sfa[12] += u64(f.nkeys - k0)
				g_sfa[3]++
			}
		}
		tq = sfa(2, tq)
		if f.nkeys > f.capacity && f.job == unsafe { nil } {
			sfilt_job_start(mut f, idx.map(s.levels[it]), []&LinCold{}, idx.map(s.names[it]))
		}
		sfa(4, tq)
	}
	tv := time.sys_mono_now()
	s.cov = []bool{len: s.levels.len}
	for i in idx {
		s.cov[i] = s.names[i] in s.sfilt.cov
	}
	mut sf := s.sfilt
	sf.recover_names(idx.map(s.names[it]))
	if sf.pt != unsafe { nil } {
		// the table names the level: its own filter is never probed on the
		// table's walk, and never pinned (C1) on the unfiltered one (P8X (a))
		for i in idx {
			if s.cov[i] && s.levels[i].im != unsafe { nil } {
				mut im := s.levels[i].im
				im.nopin = true
			}
		}
		s.pv = sfp_view(sf.pt, s.names, s.cov)
		if sfp_rebuild_due(sf.pt, s.pv) && sf.job == unsafe { nil } {
			sfilt_job_start(mut sf, idx.map(s.levels[it]), []&LinCold{}, idx.map(s.names[it]))
		}
	}
	sfa(5, tv)
}

fn (s &ColdStack) sfilt_covered() int {
	return s.cov.filter(it).len
}

fn (mut s ColdStack) stats_reset() {
	s.stats = &ColdStats{}
}

// sfilt_out — the stack filter rules `h` out (counted).
@[inline]
fn (s &ColdStack) sfilt_out(h u64) bool {
	if s.stats != unsafe { nil } {
		mut st := s.stats
		st.sfilt_probes++
	}
	return !sfilt_has(s.sfilt, h)
}

@[inline]
fn (s &ColdStack) note_read(capped bool) {
	if s.stats != unsafe { nil } {
		mut st := s.stats
		st.level_reads++
		if capped {
			st.capped_reads++
		}
	}
	if capped {
		sfp_count_read()
	}
}

// ── the lineage stack ─────────────────────────────────────────────────────

fn (mut st LinStack) sfilt_cover(cap int) {
	mut idx := []int{}
	if cap > 0 {
		for i, sg in st.segs {
			if 2 * sg.nacts >= cap && sg.v3 && sg.raw == unsafe { nil } {
				idx << i
			}
		}
	}
	prep := st.prep
	st.prep = unsafe { nil }
	defer {
		sfprep_drop(prep)
	}
	if st.sfilt == unsafe { nil } {
		if idx.len > 0 {
			w := sfprep_whole(prep, idx.map(st.names[it]), 4)
			if w != unsafe { nil } {
				st.sfilt = w
			} else {
				st.sfilt = sfilt_build_lin(idx.map(st.segs[it]), idx.map(st.names[it]))
				g_sfa[13] += u64(st.sfilt.nkeys)
			}
		}
	} else {
		mut f := st.sfilt
		tq := time.sys_mono_now()
		mut nf := sfilt_take_job(mut f)
		if nf != unsafe { nil } {
			nf.kdir = f.kdir
			nf.kpre = f.kpre
			st.sfilt = nf
			// as the refs stack's adopt: the filter it replaces lets go of
			// its words (SfiltWords), else they stay held for the process's
			// life, one more set at every doubling
			sfilt_words_release(mut f)
			f = nf
		}
		if f.pt != unsafe { nil } && f.pt.swap != unsafe { nil } {
			mut pt := f.pt
			sfs_swap_take(mut pt)
		}
		sfprep_attach(mut f, st.names, prep, nf != unsafe { nil }, 4)
		for i in idx {
			if st.names[i] !in f.cov {
				k0 := f.nkeys
				sfp_next_order(mut f, st.names, i)
				if f.kdir != '' && f.pt != unsafe { nil } && sfs_switch()
					&& sfs_keys_cover(mut f, st.names[i], st.sums[i], st.segs[i].nheads) {
					// P18X: covered from its key file, not walked
				} else if hj := sfprep_hs_of(prep, st.names[i]) {
					// M3: hashed by the job, placed here
					f.cover(st.names[i], hj)
					if f.kdir != '' {
						sfilt_keys_write_bg(f.kdir, f.kpre, st.names[i], st.sums[i], hj)
					}
				} else if f.kdir != '' {
					hs := sfilt_lin_hashes(st.segs[i])
					g_adopt_khash += u64(hs.len)
					f.cover(st.names[i], hs)
					sfilt_keys_write_bg(f.kdir, f.kpre, st.names[i], st.sums[i], hs)
				} else {
					f.cover_lin(st.names[i], st.segs[i])
					g_adopt_khash += u64(f.nkeys - k0)
				}
				g_sfa[13] += u64(f.nkeys - k0)
				g_sfa[10]++
			}
		}
		sfa(9, tq)
		if f.nkeys > f.capacity && f.job == unsafe { nil } && idx.len > 0 {
			sfilt_job_start(mut f, []&ColdRefs{}, idx.map(st.segs[it]), idx.map(st.names[it]))
		}
	}
	st.cov = []bool{len: st.segs.len}
	if st.sfilt != unsafe { nil } {
		for i in idx {
			st.cov[i] = st.names[i] in st.sfilt.cov
		}
		mut sf := st.sfilt
		sf.recover_names(idx.map(st.names[it]))
		if sf.pt != unsafe { nil } {
			for i in idx {
				if st.cov[i] && st.segs[i].im != unsafe { nil } {
					mut im := st.segs[i].im
					im.nopin = true
				}
			}
			st.pv = sfp_view(sf.pt, st.names, st.cov)
			if sfp_rebuild_due(sf.pt, st.pv) && sf.job == unsafe { nil } && idx.len > 0 {
				sfilt_job_start(mut sf, []&ColdRefs{}, idx.map(st.segs[it]), idx.map(st.names[it]))
			}
		}
	}
}

// ── the store ─────────────────────────────────────────────────────────────

// store_sfilt_dir answers where a store keeps its stack filter images and
// their name prefix: a file store's root, `.cxpack-refs-sfilt-<n>` /
// `.cxpack-lin-sfilt-<n>`; a columnar table's directory,
// `<table>.keys-sfilt-<n>` / `<table>.lin-sfilt-<n>`. '' for none (memory).
fn store_sfilt_dir(ms &MemStore, lin bool) (string, string) {
	if ms.root == '' || ms.read_only {
		return '', ''
	}
	if ms.col != unsafe { nil } {
		base := os.base(ms.root)
		return os.dir(ms.root), base + if lin { '.lin-sfilt-' } else { '.keys-sfilt-' }
	}
	return ms.root, if lin { cxpack_lin_sfilt_prefix } else { cxpack_sfilt_prefix }
}

// store_sfilt_adopt gives a new refs stack its filter before it is
// published: the previous stack's, with the newly capped levels' keys set
// (the caller holds the op-lock), or at open the image beside the levels, or
// one built from them. The image is written when due.
// Every adopt runs here, so it also renews the mapping of each level the new
// stack keeps from the previous one (ColdImage.renew; store.md §10.1 Memory:
// the pages lookups touched leave the resident set) once the pages the kept
// levels' reads touched since their renewal pass the budget (cold_renew_due,
// cx-platform-store#26: a batch reads a few pages of most levels, and the
// remap of every kept level at every commit, with the next batch faulting
// the pages back, was the committing thread's cost at 10,000,000 rows);
// store_sfilt_adopt_lin does the same for the lineage segments.
fn store_sfilt_adopt(mut ms MemStore, stp &ColdStack) {
	mut st := unsafe { stp }
	if ms.cold != unsafe { nil } && voidptr(ms.cold) != voidptr(stp) {
		mut touched := i64(0)
		for l in st.levels {
			if l.im != unsafe { nil } && cold_holds(ms.cold.levels, l) {
				touched += l.im.touched
			}
		}
		if cold_renew_due(touched) {
			tr := time.sys_mono_now()
			for l in st.levels {
				if l.im != unsafe { nil } && cold_holds(ms.cold.levels, l) {
					mut im := l.im
					im.renew()
				}
			}
			sfa(0, tr)
		}
	}
	dir, prefix := store_sfilt_dir(ms, false)
	sfilt_adopt_at(dir, prefix, store_cold_cap(ms), ms.cold, stp)
}

// sfilt_adopt_at — store_sfilt_adopt's filter part over a directory (the
// tests drive it without a store): `prev` is the stack published before
// (nil at open).
fn sfilt_adopt_at(dir string, prefix string, cap int, prev &ColdStack, stp &ColdStack) {
	mut st := unsafe { stp }
	if sfp_off() {
		// P8X arm CX_2037_SFOFF: no stack filter, built or probed — every
		// lookup walks the levels' own (C1-pinned) filters
		st.sfilt = unsafe { nil }
		st.cov = []bool{len: st.levels.len}
		return
	}
	if prev != unsafe { nil } && voidptr(prev) != voidptr(stp) {
		st.sfilt = prev.sfilt
		st.sfilt_off = prev.sfilt_off
	}
	if st.sfilt == unsafe { nil } && dir != '' && sfs_switch() {
		// P18X: the stored precise table, read by pread; walked when none is usable
		idx := st.capped_idx(cap)
		if idx.len > 0 {
			lv := idx.map(st.levels[it])
			nm := idx.map(st.names[it])
			st.sfilt = sfs_open(dir, prefix, nm, fn [lv, nm] () &StackFilter {
				return sfilt_build(lv, nm)
			}, 'refs')
		}
	}
	if st.sfilt == unsafe { nil } && dir != '' && !sfp_switch() {
		idx := st.capped_idx(cap)
		if idx.len > 0 {
			lv := idx.map(st.levels[it])
			t0 := time.now()
			if g_sfopen.on {
				nm := idx.map(st.names[it])
				sm := idx.map(st.sums[it])
				st.sfilt = sfilt_open_stream(dir, prefix, nm, fn [lv] (i int) int {
					return lv[i].size()
				}, fn [dir, prefix, lv, nm, sm] (mut f StackFilter, i int) {
					if !sfilt_keys_cover(mut f, dir, prefix, nm[i], sm[i], lv[i].size()) {
						sfopen_walked(lv[i].size(), 0)
						f.cover_refs(nm[i], lv[i])
					}
				})
			} else {
				st.sfilt = sfilt_open_at(dir, prefix, idx.map(st.names[it]), fn [lv] (i int) []u64 {
					return sfilt_refs_hashes(lv[i])
				})
			}
			if sfopen_trace {
				eprintln('cx store: refs stack filter open ${idx.len} capped levels ${time.since(t0).milliseconds()} ms: ${sfopen_stats_line()}')
			}
		}
	}
	if g_sfopen.on && dir != '' && st.sfilt != unsafe { nil } {
		mut kf := st.sfilt
		kf.kdir = dir
		kf.kpre = prefix
	}
	st.sfilt_cover(cap)
	if prev == unsafe { nil } {
		sfp_open_unpin(st.levels.map(it.im), st.cov)
	}
	tw := time.sys_mono_now()
	if dir != '' && st.sfilt != unsafe { nil } && sfilt_write_due(st.sfilt) {
		mut f := st.sfilt
		sfilt_write_bg(mut f, dir, prefix)
	}
	sfa(6, tw)
}

fn store_sfilt_adopt_lin(mut ms MemStore, stp &LinStack) {
	mut st := unsafe { stp }
	if ms.lin_cold != unsafe { nil } && voidptr(ms.lin_cold) != voidptr(stp) {
		mut touched := i64(0)
		for sg in st.segs {
			if sg.im != unsafe { nil } && lin_holds(ms.lin_cold.segs, sg) {
				touched += sg.im.touched
			}
		}
		if cold_renew_due(touched) {
			tr := time.sys_mono_now()
			for sg in st.segs {
				if sg.im != unsafe { nil } && lin_holds(ms.lin_cold.segs, sg) {
					mut im := sg.im
					im.renew()
				}
			}
			sfa(8, tr)
		}
	}
	opening := ms.lin_cold == unsafe { nil } || voidptr(ms.lin_cold) == voidptr(stp)
	cap := store_cold_cap(ms)
	dir, prefix := store_sfilt_dir(ms, true)
	if sfp_off() {
		st.sfilt = unsafe { nil }
		st.cov = []bool{len: st.segs.len}
		return
	}
	if ms.lin_cold != unsafe { nil } && voidptr(ms.lin_cold) != voidptr(stp) {
		st.sfilt = ms.lin_cold.sfilt
		st.sfilt_off = ms.lin_cold.sfilt_off
	}
	if st.sfilt == unsafe { nil } && dir != '' && sfs_switch() {
		mut idx := []int{}
		for i, sg in st.segs {
			if cap > 0 && 2 * sg.nacts >= cap && sg.v3 && sg.raw == unsafe { nil } {
				idx << i
			}
		}
		if idx.len > 0 {
			sg := idx.map(st.segs[it])
			nm := idx.map(st.names[it])
			st.sfilt = sfs_open(dir, prefix, nm, fn [sg, nm] () &StackFilter {
				return sfilt_build_lin(sg, nm)
			}, 'lineage')
		}
	}
	if st.sfilt == unsafe { nil } && dir != '' && !sfp_switch() {
		mut idx := []int{}
		for i, sg in st.segs {
			if cap > 0 && 2 * sg.nacts >= cap && sg.v3 && sg.raw == unsafe { nil } {
				idx << i
			}
		}
		if idx.len > 0 {
			sg := idx.map(st.segs[it])
			t0 := time.now()
			if g_sfopen.on {
				nm := idx.map(st.names[it])
				sm := idx.map(st.sums[it])
				st.sfilt = sfilt_open_stream(dir, prefix, nm, fn [sg] (i int) int {
					return sg[i].nheads
				}, fn [dir, prefix, sg, nm, sm] (mut f StackFilter, i int) {
					if !sfilt_keys_cover(mut f, dir, prefix, nm[i], sm[i], sg[i].nheads) {
						sfopen_walked(sg[i].nheads, 0)
						f.cover_lin(nm[i], sg[i])
					}
				})
			} else {
				st.sfilt = sfilt_open_at(dir, prefix, idx.map(st.names[it]), fn [sg] (i int) []u64 {
					return sfilt_lin_hashes(sg[i])
				})
			}
			if sfopen_trace {
				eprintln('cx store: lineage stack filter open ${idx.len} capped segments ${time.since(t0).milliseconds()} ms: ${sfopen_stats_line()}')
			}
		}
	}
	if g_sfopen.on && dir != '' && st.sfilt != unsafe { nil } {
		mut kf := st.sfilt
		kf.kdir = dir
		kf.kpre = prefix
	}
	st.sfilt_cover(cap)
	if opening {
		sfp_open_unpin(st.segs.map(it.im), st.cov)
	}
	if dir != '' && st.sfilt != unsafe { nil } && sfilt_write_due(st.sfilt) {
		mut f := st.sfilt
		sfilt_write_bg(mut f, dir, prefix)
	}
}

// store_sfilt_close — a clean close writes each filter whose covered images
// grew since its last write.
fn store_sfilt_close(mut ms MemStore) {
	cap := store_cold_cap(ms)
	if sfs_switch() {
		// P18X: a stored table's background write lands before the process
		// can end (the walked open's first image is one)
		sfilt_bg_wait()
	}
	if ms.cold != unsafe { nil } && ms.cold.sfilt != unsafe { nil } && ms.cold.sfilt.job != unsafe { nil } {
		mut st := ms.cold
		for st.sfilt.job != unsafe { nil } {
			sfilt_job_wait(st.sfilt.job)
			st.sfilt_cover(cap)
		}
	}
	if ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil }
		&& ms.lin_cold.sfilt.job != unsafe { nil } {
		mut lt := ms.lin_cold
		for lt.sfilt.job != unsafe { nil } {
			sfilt_job_wait(lt.sfilt.job)
			lt.sfilt_cover(cap)
		}
	}
	if ms.cold != unsafe { nil } && ms.cold.sfilt != unsafe { nil } {
		dir, prefix := store_sfilt_dir(ms, false)
		mut f := ms.cold.sfilt
		if dir != '' && sfilt_close_due(f) {
			sfilt_write(mut f, dir, prefix)
		}
	}
	if ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil } {
		dir, prefix := store_sfilt_dir(ms, true)
		mut f := ms.lin_cold.sfilt
		if dir != '' && sfilt_close_due(f) {
			sfilt_write(mut f, dir, prefix)
		}
	}
	// the last handle is gone: the words go too (SfiltWords; a filter without
	// words answers 'maybe'; the stacks carry none, so a lookup after this
	// reads the levels and the next adopt opens the image just written)
	if ms.cold != unsafe { nil } && ms.cold.sfilt != unsafe { nil } {
		mut f := ms.cold.sfilt
		sfilt_words_release(mut f)
		mut st := ms.cold
		st.sfilt = unsafe { nil }
		st.cov = []bool{len: st.levels.len}
	}
	if ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil } {
		mut f := ms.lin_cold.sfilt
		sfilt_words_release(mut f)
		mut lt := ms.lin_cold
		lt.sfilt = unsafe { nil }
		lt.cov = []bool{len: lt.segs.len}
	}
}

// ── the open without a rebuild (cx-private#2037 P4X, switch CX_2037_SFOPEN) ──
// The open of a 10,000,000-aggregate store peaked at 437 MB of footprint
// (collector live 67 -> 176 -> 282 MB on one thread) under sfilt_open_at:
// its rebuild kept every capped level's key hashes in one list (8 B a key)
// before it created the filter, an image decoded past its capacity was
// dropped for that rebuild (its words kept), an image was read whole onto
// the collector's heap, and every capped level an image does not name had
// its records walked (a background write lands only when the levels capped
// since the last pass a quarter of those it covers, so a store that only
// checkpointed opened with up to a quarter of its capped levels walked).
// Switched on (the default; CX_2037_SFOPEN=0 is the open above, exactly):
//   - the image is read without a heap copy: its header and digest first (a
//     reject reads 64 bytes), its words straight into their own memory
//     outside the collector's heap, the CRCs checked over them in place;
//   - an image past its capacity is kept: it answers right (bits only
//     added), and the adopt's sfilt_cover starts the doubling build in the
//     background as for any filter past its capacity;
//   - each capped level an adopt covers gets a key file beside the image
//     (<prefix>k-<level name>: its hashes, the level's CRC, a CRC), written
//     in the background; the open covers a level the image does not name
//     from its key file when the file is whole and names the level's CRC
//     and key count, and walks the level only when it is not; an image write
//     removes the key files of the levels it covers (and of levels gone);
//   - a rebuild sizes the filter from the levels' counts first, then covers
//     level by level: no list of every level's hashes.
const sfilt_keys_tag = 'k-'
const sfilt_keys_magic = 'CXSFK001'

fn sfilt_open_stream(dir string, prefix string, capped []string, count fn (int) int, cover fn (mut StackFilter, int)) &StackFilter {
	mut ss := sfopen_st()
	ss.opens++
	name, gen := sfilt_newest(dir, prefix)
	if name != '' {
		if mut f := sfilt_read_image(os.join_path(dir, name), capped) {
			ss.images++
			f.gen = gen
			f.written = f.covered.len
			for i in f.covered.len .. capped.len {
				cover(mut f, i)
			}
			if f.nkeys > f.capacity {
				// kept: the adopt's sfilt_cover starts its doubling build
				ss.overcap++
			}
			return f
		}
		ss.rejects++
	}
	ss.rebuilds++
	mut n := 0
	for i in 0 .. capped.len {
		n += count(i)
	}
	mut f := sfilt_new(2 * n)
	for i in 0 .. capped.len {
		f.ord = u64(i + 1) * sfp_gap
		cover(mut f, i)
	}
	f.rebuilt = true
	f.gen = gen
	return f
}

// sfilt_bytes_view — `n` bytes at `p` as a slice that owns nothing
fn sfilt_bytes_view(p voidptr, n int) []u8 {
	mut b := []u8{}
	unsafe {
		b.data = p
		b.len = n
		b.cap = n
		b.flags = .nofree
	}
	return b
}

fn sfilt_read_full(mut fh os.File, p &u8, n int) bool {
	mut got := 0
	for got < n {
		r := fh.read_into_ptr(unsafe { p + got }, n - got) or { return false }
		if r <= 0 {
			return false
		}
		got += r
	}
	return true
}

// sfilt_read_image — sfilt_decode over the file at `path` without a copy of
// the image on the collector's heap (the words are read into their own
// memory, little-endian as they lie on disk).
fn sfilt_read_image(path string, capped []string) ?&StackFilter {
	$if big_endian {
		return none
	}
	size := os.file_size(path)
	mut fh := os.open(path) or { return none }
	defer {
		fh.close()
	}
	mut head := []u8{len: sfilt_head}
	if !sfilt_read_full(mut fh, &u8(head.data), sfilt_head) || head[..8].bytestr() != sfilt_magic {
		return none
	}
	bits := u64(cold_u64(head, 8))
	nkeys := int(cold_u64(head, 16))
	capacity := int(cold_u64(head, 24))
	if bits == 0 || bits % 512 != 0 || bits / 8 > size || nkeys < 0 || capacity <= 0 {
		return none
	}
	nw := int(bits / 64)
	nbytes := nw * 8
	nblk := (nbytes + sfilt_crc_block - 1) / sfilt_crc_block
	if size != u64(sfilt_head + nbytes + nblk * 4 + 4) {
		return none
	}
	dg := head[32..64]
	mut n := capped.len
	for n > 0 && sfilt_names_digest(capped[..n]) != dg {
		n--
	}
	if n == 0 {
		return none
	}
	wb, words := sfilt_words_alloc(nw)
	mut tail := []u8{len: nblk * 4 + 4}
	if !sfilt_read_full(mut fh, &u8(wb.ptr), nbytes)
		|| !sfilt_read_full(mut fh, &u8(tail.data), tail.len) {
		sfilt_words_drop(wb)
		return none
	}
	raw := sfilt_bytes_view(wb.ptr, nbytes)
	for k in 0 .. nblk {
		at := k * sfilt_crc_block
		e := if at + sfilt_crc_block < nbytes { at + sfilt_crc_block } else { nbytes }
		if crc32.sum(raw[at..e]) != sfilt_u32(tail, 4 * k) {
			sfilt_words_drop(wb)
			return none
		}
	}
	ieee := crc32.new(crc32.ieee)
	mut total := ieee.update(0, head)
	total = ieee.update(total, raw)
	total = ieee.update(total, tail[..nblk * 4])
	if total != sfilt_u32(tail, nblk * 4) {
		sfilt_words_drop(wb)
		return none
	}
	mut f := &StackFilter{
		words:    words
		wb:       wb
		nb:       bits / 512
		nkeys:    nkeys
		capacity: capacity
	}
	for nm in capped[..n] {
		f.covered << nm
		f.cov[nm] = true
	}
	f.wdg = dg.clone()
	return f
}

// sfilt_keys_write_bg lands a covered level's key file in the background
// (the hashes are the caller's, handed over).
fn sfilt_keys_write_bg(dir string, pre string, name string, sum string, hs []u64) {
	if name.contains('/') {
		return
	}
	C.atomic_fetch_add_u64(voidptr(&g_sfopen.bg), 1)
	spawn fn (dir string, pre string, name string, sum string, hs []u64) {
		path := os.join_path(dir, pre + sfilt_keys_tag + name)
		tmp := path + '.tmp.${os.getpid()}'
		if _ := sfilt_keys_stream(tmp, sum, hs) {
			os.mv(tmp, path) or { os.rm(tmp) or {} }
		} else {
			os.rm(tmp) or {}
		}
		C.atomic_fetch_sub_u64(voidptr(&g_sfopen.bg), 1)
	}(dir, pre, name, sum, hs)
}

fn sfilt_keys_head(sum string, n int) []u8 {
	mut head := []u8{cap: 20 + sum.len}
	head << sfilt_keys_magic.bytes()
	cold_put_u64(mut head, i64(n))
	sfilt_put_u32(mut head, u32(sum.len))
	head << sum.bytes()
	return head
}

// sfilt_keys_stream — the key file: magic, key count, the level's CRC, the
// hashes (little-endian), a CRC-32 over all before it.
fn sfilt_keys_stream(path string, sum string, hs []u64) ! {
	$if big_endian {
		return error('big-endian')
	}
	mut out := os.create(path)!
	defer {
		out.close()
	}
	ieee := crc32.new(crc32.ieee)
	head := sfilt_keys_head(sum, hs.len)
	out.write(head)!
	raw := sfilt_bytes_view(hs.data, hs.len * 8)
	out.write(raw)!
	mut total := ieee.update(0, head)
	total = ieee.update(total, raw)
	mut tr := []u8{cap: 4}
	sfilt_put_u32(mut tr, total)
	out.write(tr)!
}

// sfilt_keys_cover sets a level's keys from its key file, when the file is
// whole and names the level's CRC and key count (its CRC is checked before
// any key is set); false sends the caller to the level's records.
fn sfilt_keys_cover(mut f StackFilter, dir string, pre string, name string, sum string, count int) bool {
	$if big_endian {
		return false
	}
	if dir == '' || name.contains('/') {
		return false
	}
	path := os.join_path(dir, pre + sfilt_keys_tag + name)
	head := sfilt_keys_head(sum, count)
	if !os.exists(path) || os.file_size(path) != u64(head.len + count * 8 + 4) {
		return false
	}
	mut fh := os.open(path) or { return false }
	defer {
		fh.close()
	}
	mut got := []u8{len: head.len}
	if !sfilt_read_full(mut fh, &u8(got.data), got.len) || got != head {
		return false
	}
	ieee := crc32.new(crc32.ieee)
	mut total := ieee.update(0, head)
	chunk := 8192 * 8
	mut buf := []u8{len: chunk}
	mut left := count * 8
	for left > 0 {
		m := if left < chunk { left } else { chunk }
		if !sfilt_read_full(mut fh, &u8(buf.data), m) {
			return false
		}
		total = ieee.update(total, buf[..m])
		left -= m
	}
	mut tr := []u8{len: 4}
	if !sfilt_read_full(mut fh, &u8(tr.data), 4) || sfilt_u32(tr, 0) != total {
		return false
	}
	fh.seek(i64(head.len), .start) or { return false }
	left = count * 8
	for left > 0 {
		m := if left < chunk { left } else { chunk }
		if !sfilt_read_full(mut fh, &u8(buf.data), m) {
			return false
		}
		for at := 0; at < m; at += 8 {
			f.add(u64(cold_u64(buf, at)))
		}
		left -= m
	}
	f.mark(name)
	mut ss := sfopen_st()
	ss.kfiles++
	return true
}
