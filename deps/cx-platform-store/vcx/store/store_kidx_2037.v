@[has_globals]
module store

import os
import cxstore
import sync.stdatomic
import time

// store_kidx_2037.v — cx-private#2037 LEVERS P9X (C3): the blocks a cold
// index search fetches, by what they hold. A search through a level's sorted
// index (doc / alias / dead-doc in a refs level, the head index of a lineage
// segment) reads an INDEX block for each probe's record offset and a RECORD
// block to compare the key there; everything else (the header, the filter
// words, a record read after the search answered) is OTHER. The counters are
// off unless CX_COLD_STATS is set or a test turns them on (kidx_count_on), so
// an untraced run pays one plain load a fetch.
@[thread_local]
__global (
	g_kidx_cls int // what the thread's next cold block fetch is for: 0 other, 1 index, 2 record, 3 a memo node's fill, 4 a run section's load
)

__global (
	g_kidx_count    bool
	g_kidx_fetch_ix u64
	g_kidx_fetch_rc u64
	g_kidx_fetch_ot u64
	g_kidx_pread_ix u64
	g_kidx_pread_rc u64
	g_kidx_pread_ot u64
	g_kidx_fetch_mf u64
	g_kidx_fetch_rp u64
	g_kidx_pread_mf u64
	g_kidx_pread_rp u64
	g_kidx_searches u64 // level index searches (a filter that passed, then a search)
	g_kidx_pre_bytes u64 // bytes of the run-prefix blocks held (off the collector's heap)
)

const kidx_other = 0
const kidx_index = 1
const kidx_record = 2
const kidx_fill = 3
const kidx_prefix = 4

fn kidx_count_on(on bool) {
	g_kidx_count = on
}

fn kidx_count_arm() {
	if os.getenv('CX_COLD_STATS') != '' {
		g_kidx_count = true
	}
}

@[inline]
fn kidx_note_fetch() {
	match g_kidx_cls {
		kidx_index { stdatomic.add_u64(&g_kidx_fetch_ix, 1) }
		kidx_record { stdatomic.add_u64(&g_kidx_fetch_rc, 1) }
		kidx_fill { stdatomic.add_u64(&g_kidx_fetch_mf, 1) }
		kidx_prefix { stdatomic.add_u64(&g_kidx_fetch_rp, 1) }
		else { stdatomic.add_u64(&g_kidx_fetch_ot, 1) }
	}
}

@[inline]
fn kidx_note_pread() {
	match g_kidx_cls {
		kidx_index { stdatomic.add_u64(&g_kidx_pread_ix, 1) }
		kidx_record { stdatomic.add_u64(&g_kidx_pread_rc, 1) }
		kidx_fill { stdatomic.add_u64(&g_kidx_pread_mf, 1) }
		kidx_prefix { stdatomic.add_u64(&g_kidx_pread_rp, 1) }
		else { stdatomic.add_u64(&g_kidx_pread_ot, 1) }
	}
}

@[inline]
fn kidx_cls(c int) {
	if g_kidx_count {
		g_kidx_cls = c
	}
}

@[inline]
fn kidx_search() {
	if g_kidx_count {
		stdatomic.add_u64(&g_kidx_searches, 1)
	}
}

struct KidxCounts {
	fetch_ix u64
	fetch_rc u64
	fetch_ot u64
	pread_ix u64
	pread_rc u64
	pread_ot u64
	fetch_mf u64
	fetch_rp u64
	pread_mf u64
	pread_rp u64
	searches u64
	walks    u64
}

fn kidx_counts() KidxCounts {
	return KidxCounts{
		fetch_ix: stdatomic.load_u64(&g_kidx_fetch_ix)
		fetch_rc: stdatomic.load_u64(&g_kidx_fetch_rc)
		fetch_ot: stdatomic.load_u64(&g_kidx_fetch_ot)
		pread_ix: stdatomic.load_u64(&g_kidx_pread_ix)
		pread_rc: stdatomic.load_u64(&g_kidx_pread_rc)
		pread_ot: stdatomic.load_u64(&g_kidx_pread_ot)
		fetch_mf: stdatomic.load_u64(&g_kidx_fetch_mf)
		fetch_rp: stdatomic.load_u64(&g_kidx_fetch_rp)
		pread_mf: stdatomic.load_u64(&g_kidx_pread_mf)
		pread_rp: stdatomic.load_u64(&g_kidx_pread_rp)
		searches: stdatomic.load_u64(&g_kidx_searches)
		walks:    stdatomic.load_u64(&g_cold_stack_walks)
	}
}

fn (a KidxCounts) minus(b KidxCounts) KidxCounts {
	return KidxCounts{
		fetch_ix: a.fetch_ix - b.fetch_ix
		fetch_rc: a.fetch_rc - b.fetch_rc
		fetch_ot: a.fetch_ot - b.fetch_ot
		pread_ix: a.pread_ix - b.pread_ix
		pread_rc: a.pread_rc - b.pread_rc
		pread_ot: a.pread_ot - b.pread_ot
		fetch_mf: a.fetch_mf - b.fetch_mf
		fetch_rp: a.fetch_rp - b.fetch_rp
		pread_mf: a.pread_mf - b.pread_mf
		pread_rp: a.pread_rp - b.pread_rp
		searches: a.searches - b.searches
		walks:    a.walks - b.walks
	}
}

fn kidx_stats_line() string {
	k := kidx_counts()
	return 'kidx fetch index=${k.fetch_ix} record=${k.fetch_rc} other=${k.fetch_ot} pread index=${k.pread_ix} record=${k.pread_rc} other=${k.pread_ot} memo-fill=${k.pread_mf} run-load=${k.pread_rp} searches=${k.searches} walks=${k.walks} kidx-on=${kidx_on()} prefix-bytes=${kidx_pre_bytes()}'
}

// The switch (CX_2037_KIDX, read once; default on, =0 the base): a refs
// level or lineage segment written while it is on carries the keyed index
// (CXREFS06 / CXLIN005) and a search of such an image compares in the index.
// Off, images are written as before and a keyed image is searched as before.
__global (
	g_kidx_mode int // 0 unread, 1 on, 2 off
)

fn kidx_on() bool {
	mut m := g_kidx_mode
	if m == 0 {
		m = if os.getenv('CX_2037_KIDX') == '0' { 2 } else { 1 }
		g_kidx_mode = m
	}
	return m == 1
}

// kidx_switch_reset — the switch is read again at its next use (tests)
fn kidx_switch_reset() {
	g_kidx_mode = 0
}

// ── the keyed index (CXREFS06 / CXLIN005) ──────────────────────────────────
// A keyed sorted index stores, for each entry, a u64 of the key's 8 bytes
// past its RUN's common prefix (big-endian, zero-padded: a < b here means
// the keys order so, equal means compare the records) and then the record's
// u64 offset — 16 bytes an entry instead of 8. A run is up to kidx_run
// consecutive entries; its prefix is the common prefix of its first and last
// key (every key between shares it), and a run is cut short before a key
// that would let two neighbours in it share the 8 bytes past that prefix (a
// tie, a record read): at the turn from cx-journal/entry/… to
// cx-journal/head/… a run of both kinds had the prefix cx-journal/, and when
// it sat at the top of the search every lookup of its kinds tied there. One prefix for a whole level does not separate
// keys that share a long head past it (cx-journal/head/… against
// cx-journal/entry/…, aliases/… against docs/…: the kit's alias and head
// entries tied on their 8 bytes 99.9 % of the time); a run's does. The runs
// are one section after the filters — u32 runs, then each run's first entry
// (u32) and prefix (u16 length + bytes) — read into memory by the first keyed
// search of the index (~30 bytes a run). A probe whose key does not share its run's prefix is decided by
// the prefix alone; one that does compares the 8 bytes, and reads the record
// only where they are equal.

const kidx_run = 1024

// kidx_enc — the 8 bytes of `s` past `cpl`, zero-padded, as a big-endian u64
@[inline]
fn kidx_enc(s string, cpl int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(if cpl + i < s.len { s[cpl + i] } else { u8(0) })
	}
	return v
}

// kidx_memo — an index value in the memo's form (cold_memo_enc's)
@[inline]
fn kidx_memo(v u64) u64 {
	return (v >> 1) | (u64(1) << 63)
}

const kidx_addr_prefix = 'sha2-256:'
const kidx_hexdigits = '0123456789abcdef'

// kidx_enc_digest — kidx_enc of the address text ('sha2-256:' + 64 lowercase
// hex digits) of the 32 digest bytes at `d`
fn kidx_enc_digest(d &u8, cpl int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		x := cpl + i
		mut ch := u8(0)
		if x < 9 {
			ch = kidx_addr_prefix[x]
		} else if x < 73 {
			n := x - 9
			b := unsafe { d[n / 2] }
			ch = kidx_hexdigits[if n % 2 == 0 { int(b >> 4) } else { int(b & 0x0f) }]
		}
		v = (v << 8) | u64(ch)
	}
	return v
}

// kidx_enc_at — kidx_enc of the `l`-byte text at `off` of an image
fn kidx_enc_at(im &ColdImage, off int, l int, cpl int) u64 {
	n := if l - cpl >= 8 {
		8
	} else if l > cpl {
		l - cpl
	} else {
		0
	}
	if n == 0 {
		return 0
	}
	mut tmp := [16]u8{}
	b := im.span(off + cpl, n, &tmp[0])
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(if i < n { b[i] } else { u8(0) })
	}
	return v
}

// kidx_put_pres writes the runs' section: each run's first entry and prefix
fn kidx_put_pres(mut b []u8, pres []string, starts []int) {
	refs_put_u32(mut b, pres.len)
	for x, p in pres {
		refs_put_u32(mut b, starts[x])
		refs_put_u16(mut b, p.len)
		cxstore.bytes_put_ptr(mut b, p.str, p.len)
	}
}

// KidxCut decides where a run ends: before a key that would make two
// neighbours in the run share 8 bytes past its prefix, or at kidx_run keys
struct KidxCut {
mut:
	first string
	last  string
	p     int // the run's prefix length (its first and last key's common prefix)
	adj   int // the longest common prefix of two neighbours in the run
	n     int
}

@[inline]
fn kidx_lcp(a string, b string) int {
	mut i := 0
	for i < a.len && i < b.len && a[i] == b[i] {
		i++
	}
	return i
}

// splits — `k` (the next key, in order) must start a new run
fn (c &KidxCut) splits(k string) bool {
	if c.n == 0 {
		return false
	}
	if c.n >= kidx_run {
		return true
	}
	np := kidx_lcp(c.first, k)
	na := kidx_lcp(c.last, k)
	ma := if na > c.adj { na } else { c.adj }
	return ma >= np + 8
}

fn (mut c KidxCut) add(k string) {
	if c.n == 0 {
		c.first = k
		c.p = k.len
		c.adj = 0
	} else {
		na := kidx_lcp(c.last, k)
		if na > c.adj {
			c.adj = na
		}
		c.p = kidx_lcp(c.first, k)
	}
	c.last = k
	c.n++
}

fn (c &KidxCut) prefix() string {
	return c.first[..c.p].clone()
}

fn (mut c KidxCut) reset() {
	c.first = ''
	c.last = ''
	c.n = 0
}

// A run block (C memory, never moved, freed at the index's close like the
// memo): u32 runs, u32 start[runs + 1] (start[runs] = the entries), u32
// o[runs + 1], then the prefixes' bytes — run r's prefix is
// bytes[o[r]..o[r + 1]]. Read from the image's section the first time a keyed
// search of the index asks (the open reads the header block alone); its
// address is published in a u64 field.

// kidx_pre_load reads the runs' section at `at` of an index of `n` entries
// into a new block
fn kidx_pre_load(im &ColdImage, at int, n int) u64 {
	np := im.u32(at)
	if np < 0 || (n > 0 && np == 0) || np > n {
		panic('cx store: checkpoint image ${im.path}: a bad index run section (${np} runs for ${n} entries) — restore the store')
	}
	mut st := []u32{cap: np + 1}
	mut o := []u32{cap: np + 1}
	mut bytes := []u8{}
	mut p := at + 4
	for x in 0 .. np {
		sx := im.u32(p)
		if (x == 0 && sx != 0) || (x > 0 && u32(sx) <= st[x - 1]) || sx >= n {
			panic('cx store: checkpoint image ${im.path}: a bad index run section (run ${x} starts at ${sx}) — restore the store')
		}
		st << u32(sx)
		l := im.u16(p + 4)
		o << u32(bytes.len)
		if l > 0 {
			bytes << im.raw(p + 6, l)
		}
		p += 6 + l
		if p > im.body {
			panic('cx store: checkpoint image ${im.path}: its index run section runs past the image — restore the store')
		}
	}
	st << u32(n)
	o << u32(bytes.len)
	head := 4 + 8 * (np + 1)
	sz := head + bytes.len
	m := unsafe { &u8(C.malloc(usize(sz))) }
	stdatomic.add_u64(&g_kidx_pre_bytes, sz)
	unsafe {
		*(&u32(m)) = u32(np)
		vmemcpy(m + 4, st.data, 4 * (np + 1))
		vmemcpy(m + 4 + 4 * (np + 1), o.data, 4 * (np + 1))
		if bytes.len > 0 {
			vmemcpy(m + head, bytes.data, bytes.len)
		}
	}
	return u64(voidptr(m))
}

// kidx_pre_get — the published block at `slot`, loaded by the first asker
// (`claim` counts askers; the others wait for it)
fn kidx_pre_get(slot &u64, claim &u64, im &ColdImage, at int, n int) u64 {
	m := kidx_slot_claim(slot, claim)
	if m != 0 {
		return m
	}
	kidx_cls(kidx_prefix)
	nm := kidx_pre_load(im, at, n)
	kidx_cls(kidx_other)
	w := kidx_slot_publish(slot, nm)
	if w != nm {
		kidx_pre_free(nm)
	}
	return w
}

fn C.atomic_compare_exchange_strong_u64(voidptr, voidptr, u64) bool

// a waiter's bound: past it the waiter loads the block itself (P7X-FIX2)
const kidx_wait_bound_ns = i64(1 * time.second)

__global (
	// waiters that passed their bound and loaded the block themselves
	g_kidx_bound_loads u64
)

// kidx_slot_claim — the block published at `slot`, or 0: the caller loads
// it and publishes it with kidx_slot_publish. `claim` counts the askers: the
// first loads, the others wait for it — for at most kidx_wait_bound_ns, then
// they load it too and the first publish wins (cx-private#2037 P7X-FIX2:
// all5's retire test hung on a block nobody loaded). The first asker is the
// one the fetch-add itself answers 0: sync.stdatomic.add_u64 re-reads the
// counter after its add, so two askers adding together both read 2 and
// neither loaded.
fn kidx_slot_claim(slot &u64, claim &u64) u64 {
	m := stdatomic.load_u64(slot)
	if m != 0 {
		return m
	}
	if C.atomic_fetch_add_u64(voidptr(claim), 1) == 0 {
		return 0
	}
	until := time.sys_mono_now() + u64(kidx_wait_bound_ns)
	for {
		w := stdatomic.load_u64(slot)
		if w != 0 {
			return w
		}
		if time.sys_mono_now() >= until {
			stdatomic.add_u64(&g_kidx_bound_loads, 1)
			return 0
		}
		time.sleep(20 * time.microsecond)
	}
	return 0
}

// kidx_slot_publish — puts the loaded block `nm` at `slot` unless another
// loader's is there already, and answers the published one (the caller frees
// `nm` when it is not)
fn kidx_slot_publish(slot &u64, nm u64) u64 {
	mut want := u64(0)
	if C.atomic_compare_exchange_strong_u64(voidptr(slot), voidptr(&want), nm) {
		return nm
	}
	return stdatomic.load_u64(slot)
}

fn kidx_pre_free(m u64) {
	if m != 0 {
		p := unsafe { &u8(voidptr(m)) }
		np := int(unsafe { *(&u32(p)) })
		o := unsafe { &u32(p + 4 + 4 * (np + 1)) }
		sz := 4 + 8 * (np + 1) + int(unsafe { o[np] })
		stdatomic.sub_u64(&g_kidx_pre_bytes, sz)
		unsafe { C.free(voidptr(m)) }
	}
}

// kidx_pre_bytes — the bytes the run-prefix blocks hold now
fn kidx_pre_bytes() u64 {
	return stdatomic.load_u64(&g_kidx_pre_bytes)
}

// kidx_pre_run_of — the run of block `m` that holds entry `i`
@[inline]
fn kidx_pre_run_of(m u64, i int) int {
	p := unsafe { &u8(voidptr(m)) }
	np := int(unsafe { *(&u32(p)) })
	st := unsafe { &u32(p + 4) }
	// the last run whose start is <= i
	mut lo := 0
	mut hi := np - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if int(unsafe { st[mid] }) <= i {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

// kidx_pre_cmp — `key` against the prefix of run `r` of block `m`: (0, its
// length) when the key starts with it, else (-1, 0) when the key orders
// before every entry of the run and (1, 0) after
fn kidx_pre_cmp(key string, m u64, r int) (int, int) {
	p := unsafe { &u8(voidptr(m)) }
	np := int(unsafe { *(&u32(p)) })
	o := unsafe { &u32(p + 4 + 4 * (np + 1)) }
	at := 4 + 8 * (np + 1) + int(unsafe { o[r] })
	pl := int(unsafe { o[r + 1] - o[r] })
	for j in 0 .. pl {
		if j >= key.len {
			return -1, 0
		}
		c := unsafe { p[at + j] }
		if key[j] != c {
			return if key[j] < c { -1 } else { 1 }, 0
		}
	}
	return 0, pl
}

// kidx_run_prefix — the common prefix of a run's first and last key
@[inline]
fn kidx_run_prefix(first string, last string) string {
	return cold_common_prefix(first, last).clone()
}

// the filter block of a CXREFS06 image: the tag, the doc and alias filters'
// offsets, the doc and alias indexes' prefix sections' offsets
const cold_refs_fblock6 = 40

// kidx_search_kx — the search of a keyed index of `n` entries at `ix` (16
// bytes an entry) for `key`, with the index's memo (cpl 0) and run prefixes;
// the record at an offset is compared with the key as the base search does
// (`kind`: 0 a doc key of `c` (digest `kd`), 1 an alias name of `c`, 2 a
// stream key of `l`). Answers the record offset or -1.
fn kidx_search_kx(im &ColdImage, ix int, n int, kp u64, m u64, key string, kind int, c &ColdRefs, l &LinCold, kd []u8) int {
	memo := if m != 0 && cold_memo_cpl(m) == 0 { cold_memo_pre(m) } else { unsafe { &u64(nil) } }
	mut lo := 0
	mut hi := n - 1
	mut node := 0
	for lo <= hi {
		mid := (lo + hi) / 2
		mut r := 0
		mut known := false
		rp, cpl := kidx_pre_cmp(key, kp, kidx_pre_run_of(kp, mid))
		if rp != 0 {
			// the key is outside the probe's whole run
			r = -rp
			known = true
		}
		k8 := if known { u64(0) } else { kidx_enc(key, cpl) }
		if !known && memo != unsafe { nil } && node < cold_memo_n {
			mv := stdatomic.load_u64(unsafe { memo + node })
			if mv == 0 {
				kidx_cls(kidx_fill)
				v := u64(im.u64(ix + 16 * mid))
				stdatomic.store_u64(unsafe { memo + node }, kidx_memo(v))
				if v != k8 {
					r = if v < k8 { -1 } else { 1 }
					known = true
				}
			} else if mv != kidx_memo(k8) {
				r = if mv < kidx_memo(k8) { -1 } else { 1 }
				known = true
			}
		}
		if !known {
			kidx_cls(kidx_index)
			v := u64(im.u64(ix + 16 * mid))
			if v != k8 {
				r = if v < k8 { -1 } else { 1 }
			} else {
				rec := int(im.u64(ix + 16 * mid + 8))
				kidx_cls(kidx_record)
				r = match kind {
					0 { c.k16_cmp(rec + 1, key, kd) }
					1 { c.im.cmp(rec + 4, c.alias_nlen(rec), key) }
					else { l.im.cmp(rec + 4, l.im.u32(rec), key) }
				}
				if r == 0 {
					kidx_cls(kidx_other)
					return rec
				}
			}
		}
		if r < 0 {
			lo = mid + 1
			node = 2 * node + 2
		} else {
			hi = mid - 1
			node = 2 * node + 1
		}
	}
	kidx_cls(kidx_other)
	return -1
}

// doc_find_kx / alias_find_kx — doc_find_at's / alias_find_at's search of a
// keyed index (CXREFS06)
fn (c &ColdRefs) doc_find_kx(key string, kd []u8) int {
	kp := kidx_pre_get(&c.dkp, &c.dkc, c.im, c.dpo, c.ndocs)
	return kidx_search_kx(c.im, c.di, c.ndocs, kp, c.doc_memo(), key, 0, c, unsafe { nil }, kd)
}

fn (c &ColdRefs) alias_find_kx(name string) int {
	kp := kidx_pre_get(&c.akp, &c.akc, c.im, c.apo, c.nalias)
	return kidx_search_kx(c.im, c.ai, c.nalias, kp, c.alias_memo(), name, 1, c, unsafe { nil },
		[]u8{})
}

// head_kx — LinCold.head's search of a keyed head index (CXLIN005)
fn (c &LinCold) head_kx(key string) i64 {
	kp := kidx_pre_get(&c.hkp, &c.hkc, c.im, c.hpo, c.nheads)
	rec := kidx_search_kx(c.im, c.hi, c.nheads, kp, c.head_memo(), key, 2, unsafe { nil }, c,
		[]u8{})
	if rec < 0 {
		return 0
	}
	return c.im.u64(rec + 4 + c.im.u32(rec))
}

// k16_enc — the index value (kidx_enc) of the u16-length field at `at`:
// a stored digest as its address text
fn (c &ColdRefs) k16_enc(at int, cpl int) u64 {
	l := c.im.u16(at)
	if c.v5 && l == cold_k16_digest {
		mut tmp := [32]u8{}
		d := c.im.span(at + 2, 32, &tmp[0])
		return kidx_enc_digest(unsafe { &u8(d.data) }, cpl)
	}
	return kidx_enc_at(c.im, at + 2, l, cpl)
}

// doc_enc / alias_enc — the index value of a doc record's key / an alias
// record's name
fn (c &ColdRefs) doc_enc(rec int, cpl int) u64 {
	return c.k16_enc(rec + 1, cpl)
}

fn (c &ColdRefs) alias_enc(rec int, cpl int) u64 {
	return kidx_enc_at(c.im, rec + 4, c.alias_nlen(rec), cpl)
}

// KidxRuns — a merge's keyed index written run by run: the entries of a run
// are held (their level and record) until it ends, then written with the 8
// bytes past its prefix; `pres` / `starts` collect the runs
struct KidxRuns {
mut:
	doc    bool
	src    []int
	rec    []int
	off    []i64
	cut    KidxCut
	done   int
	pres   []string
	starts []int
	// P23X (CX_2037_CKLEAN, store_cklean_2037.v): each entry's key is rendered
	// into `kb` and the cut's first and last keys are held in `fb` / `lb`, not
	// built as a new string an entry (~220 B a doc key at a checkpoint's merge)
	lean bool
	kb   []u8
	fb   []u8
	lb   []u8
}

fn kidx_runs(doc bool) KidxRuns {
	lean := cklean_on()
	return KidxRuns{
		doc:  doc
		src:  []int{cap: kidx_run}
		rec:  []int{cap: kidx_run}
		off:  []i64{cap: kidx_run}
		lean: lean
		kb:   if lean { []u8{len: 128} } else { []u8{} }
		fb:   if lean { []u8{len: 128} } else { []u8{} }
		lb:   if lean { []u8{len: 128} } else { []u8{} }
	}
}

// kidx_buf_put copies `n` bytes at `d` into `b` (grown when short); answers a
// string view of them, valid until `b` is next written
fn kidx_buf_put(mut b []u8, d &u8, n int) string {
	if b.len < n {
		b = []u8{len: n + n / 2}
	}
	if n > 0 {
		unsafe { vmemcpy(b.data, d, n) }
	}
	return unsafe { tos(&u8(b.data), n) }
}

// key_into renders record `rec`'s key (a doc's key text, an alias's name) of
// `l` into k.kb: the text doc_key_at / alias_name_at answer, as a view of k.kb
fn (mut k KidxRuns) key_into(l &ColdRefs, rec int) string {
	if k.doc {
		at := rec + 1
		n := l.im.u16(at)
		if l.v5 && n == cold_k16_digest {
			mut tmp := [32]u8{}
			d := l.im.span(at + 2, 32, &tmp[0])
			if k.kb.len < 73 {
				k.kb = []u8{len: 128}
			}
			for i in 0 .. 9 {
				k.kb[i] = kidx_addr_prefix[i]
			}
			for i in 0 .. 32 {
				k.kb[9 + 2 * i] = kidx_hexdigits[int(d[i] >> 4)]
				k.kb[10 + 2 * i] = kidx_hexdigits[int(d[i] & 0x0f)]
			}
			return unsafe { tos(&u8(k.kb.data), 73) }
		}
		mut t := [cold_stack_key]u8{}
		v := l.im.span(at + 2, n, &t[0])
		return kidx_buf_put(mut k.kb, v.data, n)
	}
	n := l.alias_nlen(rec)
	mut t := [cold_stack_key]u8{}
	v := l.im.span(rec + 4, n, &t[0])
	return kidx_buf_put(mut k.kb, v.data, n)
}

// add holds one entry (record `rec` of ls[src], written at `off`)
fn (mut k KidxRuns) add(ls []&ColdRefs, src int, rec int, off i64, mut img []u8, mut sp ColdSpill) ! {
	l := ls[src]
	if k.lean {
		key := k.key_into(l, rec)
		if k.cut.splits(key) {
			k.flush(ls, mut img, mut sp)!
		}
		// the cut keeps views: the first key copied into fb, the last one's
		// buffer kept as lb (and the old lb renders the next key)
		if k.cut.n == 0 {
			first := kidx_buf_put(mut k.fb, key.str, key.len)
			k.cut.add(first)
		} else {
			k.cut.add(key)
		}
		if k.cut.n == 1 {
			k.cut.last = kidx_buf_put(mut k.lb, key.str, key.len)
		} else {
			k.kb, k.lb = k.lb, k.kb
		}
		k.src << src
		k.rec << rec
		k.off << off
		return
	}
	key := if k.doc { l.doc_key_at(rec) } else { l.alias_name_at(rec) }
	if k.cut.splits(key) {
		k.flush(ls, mut img, mut sp)!
	}
	k.cut.add(key)
	k.src << src
	k.rec << rec
	k.off << off
}

// flush writes the held run
fn (mut k KidxRuns) flush(ls []&ColdRefs, mut img []u8, mut sp ColdSpill) ! {
	n := k.src.len
	if n == 0 {
		return
	}
	pre := k.cut.prefix()
	for x in 0 .. n {
		l := ls[k.src[x]]
		v := if k.doc { l.doc_enc(k.rec[x], pre.len) } else { l.alias_enc(k.rec[x], pre.len) }
		cold_put_u64(mut img, i64(v))
		cold_put_u64(mut img, k.off[x])
		sp.spill(mut img)!
	}
	k.pres << pre
	k.starts << k.done
	k.done += n
	k.src.clear()
	k.rec.clear()
	k.off.clear()
	k.cut.reset()
}

// kidx_keys_encode — the values of sorted `keys` run by run, the runs'
// prefixes and first entries, for a writer that holds the keys
fn kidx_keys_encode(keys []string) ([]u64, []string, []int) {
	mut out := []u64{cap: keys.len}
	mut pres := []string{}
	mut starts := []int{}
	mut c := KidxCut{}
	mut s := 0
	for i, k in keys {
		if c.splits(k) {
			pre := c.prefix()
			for x in s .. i {
				out << kidx_enc(keys[x], pre.len)
			}
			pres << pre
			starts << s
			s = i
			c.reset()
		}
		c.add(k)
	}
	if c.n > 0 {
		pre := c.prefix()
		for x in s .. keys.len {
			out << kidx_enc(keys[x], pre.len)
		}
		pres << pre
		starts << s
	}
	return out, pres, starts
}

// KidxLinRuns — a lineage merge's head keys held run by run (they are
// written before the index): flush sets each one's value into `enc`
struct KidxLinRuns {
mut:
	keys   []string
	cut    KidxCut
	pres   []string
	starts []int
	// P23X (CX_2037_CKLEAN, store_cklean_2037.v): the run's keys are copied
	// into one arena held for the merge (`ab`, `ao` their ends), the cut's
	// first and last keys into `fb` / `lb` — not a string cloned a head key
	lean bool
	ab   []u8
	ao   []int
	fb   []u8
	lb   []u8
}

fn kidx_lin_runs() KidxLinRuns {
	if !cklean_on() {
		return KidxLinRuns{}
	}
	return KidxLinRuns{
		lean: true
		ab:   []u8{cap: 16 * 1024}
		ao:   []int{cap: kidx_run}
		fb:   []u8{len: 128}
		lb:   []u8{len: 128}
	}
}

fn (mut k KidxLinRuns) add(key string, mut enc []u64) {
	if k.lean {
		if k.cut.splits(key) {
			k.flush(mut enc)
		}
		if k.cut.n == 0 {
			k.cut.add(kidx_buf_put(mut k.fb, key.str, key.len))
		} else {
			k.cut.add(key)
		}
		k.cut.last = kidx_buf_put(mut k.lb, key.str, key.len)
		unsafe { k.ab.push_many(key.str, key.len) }
		k.ao << k.ab.len
		enc << 0
		return
	}
	kc := key.clone()
	if k.cut.splits(kc) {
		k.flush(mut enc)
	}
	k.cut.add(kc)
	k.keys << kc
	enc << 0
}

fn (mut k KidxLinRuns) flush(mut enc []u64) {
	if k.lean {
		n := k.ao.len
		if n == 0 {
			return
		}
		pre := k.cut.prefix()
		base := enc.len - n
		mut s0 := 0
		for x in 0 .. n {
			e := k.ao[x]
			enc[base + x] = kidx_enc(unsafe { tos(&u8(k.ab.data) + s0, e - s0) }, pre.len)
			s0 = e
		}
		k.pres << pre
		k.starts << base
		unsafe {
			k.ab.grow_len(-k.ab.len)
			k.ao.grow_len(-k.ao.len)
		}
		k.cut.reset()
		return
	}
	n := k.keys.len
	if n == 0 {
		return
	}
	pre := k.cut.prefix()
	base := enc.len - n
	for x in 0 .. n {
		enc[base + x] = kidx_enc(k.keys[x], pre.len)
	}
	k.pres << pre
	k.starts << base
	k.keys.clear()
	k.cut.reset()
}
