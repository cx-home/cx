@[has_globals]
module store

import hash.crc32
import os
import sync.stdatomic
import time

// The precise stack filter as a stored image (cx-private#2037 P18X; switch
// CX_2037_SFSMALL=1, read with CX_2037_SFPREC=1; unset or 0 = SFPREC as
// before: the table is walked from every capped level at each open, 48-68 s
// on the 10 M kit). The table (store_stack_filter_prec.v) is written beside
// the stack — `<stack filter prefix>p-<generation>`, CXSFLT02 — when its
// write is due (a quarter more capped levels than the last image names, as
// CXSFLT01) and at a clean close, and the open keeps its file open and
// reads it by PREAD (design-private2037o's ruling 14:55 ET 12-04, as 10X
// PACKFD reads packs): no key of a level it names is hashed, no entry is in
// the process — a lookup preads its fingerprint's two 8-byte buckets a
// stored sub-table; the page cache holds the file, as it holds RocksDB's
// tables. Slots, hot keys and stashes (small) are in memory.
// The image is derived, never authority: one not whole (CRCs), or whose
// digest names no prefix of the capped levels, is not used (the open walks
// the levels, as SFPREC). A wrong level from a fingerprint clash is read and
// not found, then the walk goes on as SFPREC's does (answers identical).
//
// Layout (little-endian): a 128-byte head — magic, keys, slots, sub-tables,
// hot keys, meta bytes, entries offset, entries bytes (u64 each), the digest
// of the covered names (32), the meta CRC and the entries CRC (u32 each) —
// then the meta (slot order, keys and name; hot key and slot; each
// sub-table's buckets, entries and stash), then from a 16 KiB boundary each
// sub-table's 16-bit entries (each from a 16 KiB boundary), then a CRC of
// the head's first 104 bytes.
//
// Writes from the live table: the newest sub-table (the one adds go to) is
// sealed first — a fresh one takes the next adds — so every sub-table the
// background write reads is immutable; it holds their memory (SfiltWords)
// or their file (SfsFile) until it is done.
const sfs_magic = 'CXSFLT02'
// P25X: every cuckoo sub-table blocked (the first bucket and the
// fingerprint from the key hash's high 32 bits, the second bucket in the
// first one's block, sfp_blk; the overflow folded in, store_sfs_fold_2037.v);
// CXSFLT02's are read as before (two reads a key). CXSFLT03 (blocked, the
// bucket from the low 32 bits) is not read: the open walks
const sfs_magic_blk = 'CXSFLT04'
const sfs_head = 128
const sfs_align = 16384
// P18X-REGROW: the bytes of in-memory sub-tables (keys capped since the last
// image) past which the image write is due (cx-private#2037, pp2037-p18xa2)
const sfs_mem_due_default = i64(3) << 19 // 1.5 MiB

__global (
	g_sfs_stored     u64 // bytes of stored entries read by pread (counted, P18X)
	g_sfs_preads     u64 // bucket preads of stored sub-tables
	g_sfs_opens      u64 // opens that took a stored table
	g_sfs_rejects    u64 // stored tables not used (not whole, digest, size)
	g_sfs_writes     u64 // stored tables written
	g_sfs_mem_due    i64 // the largest in-memory sub-table's bytes; 0 = sfs_mem_due_default (a test sets less)
	g_sfs_swaps      u64 // images whose sub-tables an adopt took (P18X-REGROW)
	g_sfs_reject_why string // the last stored table not used, and why (a test's line)
	g_sfs_folds      u64    // image writes that folded the overflow into the base (P25X)
)

// sfs_switch — CX_2037_SFSMALL (on unless =0: the landing default) with the precise table on
fn sfs_switch() bool {
	return sfp_switch() && os.getenv('CX_2037_SFSMALL') != '0'
}

fn sfs_up(n i64) i64 {
	return (n + sfs_align - 1) / sfs_align * sfs_align
}

fn sfs_stats_line() string {
	return 'sfsmall=${if sfs_switch() {
		1
	} else {
		0
	}} sfsmall-swaps=${stdatomic.load_u64(&g_sfs_swaps)} sfsmall-stored-bytes=${stdatomic.load_u64(&g_sfs_stored)} sfsmall-preads=${stdatomic.load_u64(&g_sfs_preads)} sfprec-bytes-max=${g_sfp_bytes_max} sfsmall-opens=${stdatomic.load_u64(&g_sfs_opens)} sfsmall-rejects=${stdatomic.load_u64(&g_sfs_rejects)} sfsmall-writes=${stdatomic.load_u64(&g_sfs_writes)} sfsmall-folds=${stdatomic.load_u64(&g_sfs_folds)} key-scans=${stdatomic.load_u64(&g_sfp_key_scans)} ${sfr_line()}'
}

// SfsFile — a stored table's file, held open while a table (or an image
// write) reads it; closed when the last holder lets go
@[heap]
struct SfsFile {
mut:
	fd    int
	bytes u64 // its entries' bytes (counted in g_sfs_stored)
	refs  u64 // atomic: the holders
	id    u64 // P25X: never reused (the threads' answer memos name it)
}

fn sfs_file_acquire(f &SfsFile) {
	if f != unsafe { nil } {
		C.atomic_fetch_add_u64(voidptr(&f.refs), 1)
	}
}

fn sfs_file_drop(f &SfsFile) {
	if f == unsafe { nil } {
		return
	}
	if C.atomic_fetch_sub_u64(voidptr(&f.refs), 1) == 1 {
		stdatomic.sub_u64(&g_sfs_stored, int(f.bytes))
		os.fd_close(f.fd)
	}
}

// sfs_span preads `nb` consecutive buckets at `off` (one read, P25X)
@[inline]
fn sfs_span(f &SfsFile, off i64, nb int, out &u16) bool {
	stdatomic.add_u64(&g_sfs_preads, 1)
	sfr_note_read(0)
	return cold_pread(f.fd, voidptr(out), nb * sfp_bucket * 2, off) == nb * sfp_bucket * 2
}

// sfs_bucket preads one bucket (sfp_bucket 16-bit entries) at `off`
@[inline]
fn sfs_bucket(f &SfsFile, off i64, out &u16) bool {
	stdatomic.add_u64(&g_sfs_preads, 1)
	sfr_note_read(0)
	return cold_pread(f.fd, voidptr(out), sfp_bucket * 2, off) == sfp_bucket * 2
}

// SfsSnap — what one image write reads: immutable sub-tables (held), and
// copies of the slots and hot keys taken under the caller's lock
struct SfsSub {
mut:
	nbk   u64
	n     int
	stash []u64
	ptr   voidptr
	wb    &SfiltWords = unsafe { nil }
	sf    &SfsFile    = unsafe { nil }
	foff  i64
	blk   bool // P25X
}

// SfsWide — one source of the merged wide overflow (slice F3): a sealed
// in-memory one (ptr over nbk places) or the stored one (sf at foff, wlen
// places in h32 order)
struct SfsWide {
	ptr  voidptr
	nbk  u64
	wb   &SfiltWords = unsafe { nil }
	sf   &SfsFile    = unsafe { nil }
	foff i64
	wlen u64
	n    int
}

struct SfsSnap {
mut:
	nkeys   int
	sname   []string
	sord    []u64
	scount  []int
	hot_h   []u64
	hot_s   []int
	subs    []SfsSub
	covered []string
	// the table's sub-tables the image holds, in its order (P18X-REGROW: the
	// adopt after the write reads them from the image and drops their memory)
	src []&SfpSub
	t   &SfpTable = unsafe { nil }
	// slice F3: the wide overflow's sources, merged into ONE by the write
	wide []SfsWide
	wsrc []&SfpSub
}

// SfsSwap — a background image write's result, taken by the next adopt
// (P18X-REGROW): `done` (atomic) once the write ended; `ok` when it landed at
// `path` with its sub-tables' entries at `offs` (`bytes` of entries in all)
@[heap]
struct SfsSwap {
mut:
	done  u64
	ok    bool
	path  string
	offs  []i64
	bytes i64
	src   []&SfpSub
	// slice F3: the merged wide overflow (when `wsrc` is not empty)
	wsrc   []&SfpSub
	woff   i64
	wslots u64
	wlen   u64
	wn     int
	// P25X: the overflow folded into src[fhost] (wsrc are then dropped)
	folded bool
	fhost  int
	fstash []u64
	fn_    int
}

fn sfs_due_bytes() i64 {
	return if g_sfs_mem_due > 0 { g_sfs_mem_due } else { sfs_mem_due_default }
}

// sfs_keys_of — the keys a sub-table of `bytes` holds (sfp_sub_new's sizing)
fn sfs_keys_of(bytes i64) int {
	return int(bytes * 93 / 200)
}

// sfs_mem — the table's in-memory sub-tables: their bytes, their count and
// the keys they hold (P18X-REGROW)
fn sfs_mem(t &SfpTable) (i64, int, int) {
	mut b := i64(0)
	mut n := 0
	mut k := 0
	for s in t.subs {
		if s.wb != unsafe { nil } {
			b += i64(s.wb.len)
			n++
			k += s.n + s.stash.len
		}
	}
	return b, n, k
}

// sfs_mem_due — with the switch the image write is also due once the newest
// in-memory sub-table (the one adds go to) is 85 % full — the write then
// seals ONE sub-table, and its successor (sfs_snap) is sized to the largest
// (g_sfs_mem_due) — or the in-memory sub-tables pass twice that; and no
// earlier write is still to be taken. Every write adds its sub-tables to the
// stored ones, and a lookup preads two buckets of each and reads a wrong
// level for ~2 % of keys a sub-table: due at every overflow, 8 writes in 60 s
// of W2 64 writers read 99.8 bucket preads an append and 3,514 vs 5,524
// ops/s; due at 2 MiB with sub-tables grown 3x, 4 sealed at a write: 35.5
// and 4,797.
fn sfs_mem_due(t &SfpTable) bool {
	if t.swap != unsafe { nil } || t.broken {
		return false
	}
	last := t.subs[t.subs.len - 1]
	if last.wide {
		// slice F3: due once the in-memory keys would fill half the due
		// bytes of wide entries at 70 % (1.5 MiB: ~68.8 K keys, held in
		// 64 + 128 + 256 + 512 KiB)
		_, _, k := sfs_mem(t)
		if i64(k) * 800 >= sfs_due_bytes() * 35 {
			return true
		}
	} else if last.wb != unsafe { nil } && i64(last.n) * 100 >= i64(last.nbk) * sfp_bucket * 85 {
		return true
	}
	b, _, _ := sfs_mem(t)
	return b >= 2 * sfs_due_bytes()
}

// sfs_fresh_keys — a new in-memory sub-table's keys: `k`, 65536 at least,
// the largest sub-table's (g_sfs_mem_due bytes) at most
fn sfs_fresh_keys(k int) int {
	mut hi := sfs_keys_of(sfs_due_bytes())
	if hi < 65536 {
		hi = 65536
	}
	return if k < 65536 {
		65536
	} else if k > hi {
		hi
	} else {
		k
	}
}

// sfs_swap_take — at an adopt (the op-lock held, no reader off it): a
// finished background write's sub-tables are read from its image from now
// on; their memory goes back (P18X-REGROW). A sub-table the table no longer
// holds (a rebuild replaced it) is skipped.
fn sfs_swap_take(mut t SfpTable) {
	sw := t.swap
	if sw == unsafe { nil } || stdatomic.load_u64(&sw.done) == 0 {
		return
	}
	t.swap = unsafe { nil }
	if !sw.ok {
		return
	}
	mut fh := os.open(sw.path) or { return }
	mut live := []int{}
	for i, src in sw.src {
		if t.subs.any(voidptr(it) == voidptr(src)) {
			live << i
		}
	}
	// slice F3: the merged wide overflow replaces every source it read
	// (all still held, else a rebuild replaced the table: none is swapped)
	mut wlive := sw.wsrc.len > 0
	for src in sw.wsrc {
		if !t.subs.any(voidptr(it) == voidptr(src)) {
			wlive = false
		}
	}
	if live.len == 0 && !wlive {
		fh.close()
		return
	}
	if sw.folded && (!wlive || sw.fhost !in live) {
		// P25X: a folded image holds the overflow inside its host: taken
		// whole or not at all
		fh.close()
		return
	}
	nf := &SfsFile{
		fd:    fh.fd
		bytes: u64(sw.bytes)
		refs:  u64(live.len + if wlive && !sw.folded { 1 } else { 0 })
		id:    sfs_file_id()
	}
	stdatomic.add_u64(&g_sfs_stored, int(sw.bytes))
	for i in live {
		mut s := sw.src[i]
		owb := s.wb
		osf := s.sf
		if sw.folded && i == sw.fhost {
			s.stash = sw.fstash.clone()
			s.n = sw.fn_
		}
		s.sf = nf
		s.foff = sw.offs[i]
		s.ents = []u16{}
		s.wb = unsafe { nil }
		if owb != unsafe { nil } {
			stdatomic.sub_u64(&g_sfp_bytes, int(owb.len))
		}
		sfilt_words_drop(owb)
		sfs_file_drop(osf)
	}
	if wlive {
		for k in 0 .. sw.wsrc.len {
			mut s := sw.wsrc[k]
			owb := s.wb
			osf := s.sf
			if k == 0 && !sw.folded {
				s.sf = nf
				s.foff = sw.woff
				s.nbk = sw.wslots
				s.wlen = sw.wlen
				s.n = sw.wn
			} else {
				s.sf = unsafe { nil }
				s.nbk = 0
				s.n = 0
			}
			s.w = []u64{}
			s.wb = unsafe { nil }
			if owb != unsafe { nil } {
				stdatomic.sub_u64(&g_sfp_bytes, int(owb.len))
			}
			sfilt_words_drop(owb)
			sfs_file_drop(osf)
		}
		gone := if sw.folded { sw.wsrc } else { sw.wsrc[1..] }
		t.subs = t.subs.filter(fn [gone] (x &SfpSub) bool {
			return !gone.any(voidptr(it) == voidptr(x))
		})
	}
	t.stored = sw.bytes
	stdatomic.add_u64(&g_sfs_swaps, 1)
}

// sfs_snap seals the table's newest sub-table (when it holds any entry) and
// takes the image's view of it; the caller holds the op-lock
fn sfs_snap(mut f StackFilter) ?SfsSnap {
	if f.pt == unsafe { nil } {
		return none
	}
	mut t := f.pt
	if t.broken {
		return none
	}
	last := t.subs[t.subs.len - 1]
	if last.n > 0 || last.stash.len > 0 {
		// P18X-REGROW: sized to the keys capped since the last image
		// slice F3: the wide overflow takes the next adds
		t.subs << sfp_wide_new(sfw_first_bytes())
	}
	mut subs := []SfsSub{}
	mut src := []&SfpSub{}
	mut wide := []SfsWide{}
	mut wsrc := []&SfpSub{}
	for i in 0 .. t.subs.len - 1 {
		s := t.subs[i]
		if s.n == 0 && s.stash.len == 0 {
			continue
		}
		if s.wide {
			sfilt_words_acquire(s.wb)
			sfs_file_acquire(s.sf)
			wsrc << s
			mut wptr := unsafe { voidptr(nil) }
			if s.sf == unsafe { nil } {
				wptr = s.w.data
			}
			wide << SfsWide{
				ptr:  wptr
				nbk:  s.nbk
				wb:   s.wb
				sf:   s.sf
				foff: s.foff
				wlen: s.wlen
				n:    s.n
			}
			continue
		}
		sfilt_words_acquire(s.wb)
		sfs_file_acquire(s.sf)
		src << s
		subs << SfsSub{
			nbk:   s.nbk
			n:     s.n
			stash: s.stash.clone()
			ptr:   s.ents.data
			wb:    s.wb
			sf:    s.sf
			foff:  s.foff
			blk:   s.blk
		}
	}
	mut hh := []u64{cap: t.hot.len}
	mut hs := []int{cap: t.hot.len}
	for h, sl in t.hot {
		hh << h
		hs << sl
	}
	return SfsSnap{
		nkeys:   t.nkeys
		sname:   t.sname.clone()
		sord:    t.sord.clone()
		scount:  t.scount.clone()
		hot_h:   hh
		hot_s:   hs
		subs:    subs
		covered: f.covered.clone()
		src:     src
		t:       t
		wide:    wide
		wsrc:    wsrc
	}
}

fn sfs_snap_drop(sn SfsSnap) {
	for s in sn.subs {
		sfilt_words_drop(s.wb)
		sfs_file_drop(s.sf)
	}
	for w in sn.wide {
		sfilt_words_drop(w.wb)
		sfs_file_drop(w.sf)
	}
}

// SfwRead — a stored wide overflow's entries in order (a streaming read)
struct SfwRead {
mut:
	fd   int
	foff i64
	wlen u64
	pos  u64
	buf  []u64
	bi   int
	bn   int
	bad  bool
}

fn (mut r SfwRead) next() u64 {
	for {
		if r.bi >= r.bn {
			if r.pos >= r.wlen || r.bad {
				return 0
			}
			m := if r.wlen - r.pos < u64(r.buf.len) { int(r.wlen - r.pos) } else { r.buf.len }
			if cold_pread(r.fd, r.buf.data, m * 8, r.foff + i64(r.pos) * 8) != m * 8 {
				r.bad = true
				return 0
			}
			r.pos += u64(m)
			r.bi = 0
			r.bn = m
		}
		e := r.buf[r.bi]
		r.bi++
		if e != 0 {
			return e
		}
	}
	return 0
}

// SfwMerge — the sorted in-memory entries merged with the stored ones,
// each entry once, in order
struct SfwMerge {
mut:
	mem  []u64
	mi   int
	st   SfwRead
	has  bool
	sv   u64
	last u64
}

fn sfw_merge_new(mem []u64, st SfsWide) SfwMerge {
	mut m := SfwMerge{
		mem: mem
	}
	if st.sf != unsafe { nil } {
		m.st = SfwRead{
			fd:   st.sf.fd
			foff: st.foff
			wlen: st.wlen
			buf:  []u64{len: 1 << 16}
		}
		m.has = true
		m.sv = m.st.next()
	}
	return m
}

fn (mut m SfwMerge) next() u64 {
	for {
		mut e := u64(0)
		mv := if m.mi < m.mem.len { m.mem[m.mi] } else { u64(0) }
		if mv != 0 && (m.sv == 0 || mv <= m.sv) {
			e = mv
			m.mi++
		} else if m.sv != 0 {
			e = m.sv
			m.sv = m.st.next()
		} else {
			return 0
		}
		if e != m.last {
			m.last = e
			return e
		}
	}
	return 0
}

// SfwPlan — the merged overflow's shape (counted by a first pass)
struct SfwPlan {
mut:
	mem    []u64
	st     SfsWide
	n      int
	nslots u64
	wlen   u64
}

fn sfw_plan(sn SfsSnap) !SfwPlan {
	mut p := SfwPlan{}
	mut est := 0
	mut first := true
	for w in sn.wide {
		if w.sf != unsafe { nil } && first {
			p.st = w
			first = false
			est += w.n
			continue
		}
		if w.sf != unsafe { nil } {
			// a second stored overflow (none is written so): read whole
			mut r := SfwRead{
				fd:   w.sf.fd
				foff: w.foff
				wlen: w.wlen
				buf:  []u64{len: 1 << 16}
			}
			for {
				e := r.next()
				if e == 0 {
					break
				}
				p.mem << e
			}
			if r.bad {
				return error('stored wide overflow unreadable')
			}
			continue
		}
		ws := unsafe { &u64(w.ptr) }
		for i in 0 .. int(w.nbk) {
			e := unsafe { ws[i] }
			if e != 0 {
				p.mem << e
			}
		}
	}
	p.mem.sort()
	est += p.mem.len
	p.nslots = u64(est) * 10 / 6
	if p.nslots < 64 {
		p.nslots = 64
	}
	mut m := sfw_merge_new(p.mem, p.st)
	mut prev := i64(-1)
	for {
		e := m.next()
		if e == 0 {
			break
		}
		ideal := i64(sfw_ideal(sfw_h32(e), p.nslots))
		prev = if ideal > prev { ideal } else { prev + 1 }
		p.n++
	}
	if m.st.bad {
		return error('stored wide overflow unreadable')
	}
	p.wlen = u64(prev + 1)
	return p
}

// the flag on a sub-table record's first field: the wide overflow (slice F3;
// its fields are then places, entries, and places written — no stash)
const sfs_wide_flag = u64(1) << 62

fn sfs_meta(sn SfsSnap, wp &SfwPlan) []u8 {
	mut m := []u8{cap: 64 + sn.sname.len * 64 + sn.hot_h.len * 16 + sn.subs.len * 300}
	for i, nm in sn.sname {
		cold_put_u64(mut m, i64(sn.sord[i]))
		cold_put_u64(mut m, i64(sn.scount[i]))
		sfilt_put_u32(mut m, u32(nm.len))
		m << nm.bytes()
	}
	for i, h in sn.hot_h {
		cold_put_u64(mut m, i64(h))
		cold_put_u64(mut m, i64(sn.hot_s[i]))
	}
	for s in sn.subs {
		cold_put_u64(mut m, i64(s.nbk))
		cold_put_u64(mut m, i64(s.n))
		cold_put_u64(mut m, i64(s.stash.len))
		for x in s.stash {
			cold_put_u64(mut m, i64(x))
		}
	}
	if wp != unsafe { nil } {
		cold_put_u64(mut m, i64(sfs_wide_flag | wp.nslots))
		cold_put_u64(mut m, i64(wp.n))
		cold_put_u64(mut m, i64(wp.wlen))
	}
	return m
}

// SfsOut — where an image's sub-tables landed (and its merged overflow)
struct SfsOut {
	offs   []i64
	bytes  i64
	woff   i64
	wslots u64
	wlen   u64
	wn     int
	// P25X: the overflow folded into sub-table `fhost` (its stash and
	// entries after), no stored overflow
	folded bool
	fhost  int
	fstash []u64
	fn_    int
}

// sfs_stream writes the image of `sn` to `path`
fn sfs_stream(sn SfsSnap, path string) !SfsOut {
	$if big_endian {
		return error('big-endian')
	}
	if sn.subs.any(it.blk) && sn.subs.any(!it.blk) {
		// P25X: one magic says how every cuckoo sub-table is read
		return error('blocked and unblocked sub-tables')
	}
	mut wp := unsafe { &SfwPlan(nil) }
	// P25X: the in-memory overflow folded into the blocked host, when it fits
	mut fold := sfb_fold_plan(sn) or { SfbFold{
		host: -1
	} }
	mut msubs := sn.subs.clone()
	if fold.host >= 0 {
		msubs[fold.host].stash = fold.stash.clone()
		msubs[fold.host].n = fold.n
	} else if sn.wide.len > 0 {
		pl := sfw_plan(sn)!
		if pl.n > 0 {
			wp = &SfwPlan{
				...pl
			}
		}
	}
	meta := sfs_meta(SfsSnap{
		...sn
		subs: msubs
	}, wp)
	ents_off := sfs_up(sfs_head + meta.len)
	mut ents_len := i64(0)
	for s in sn.subs {
		ents_len += sfs_up(i64(s.nbk) * sfp_bucket * 2)
	}
	if wp != unsafe { nil } {
		ents_len += sfs_up(i64(wp.wlen) * 8)
	}
	mut out := os.create(path)!
	defer {
		out.close()
	}
	mut head := []u8{len: sfs_head}
	out.write(head)!
	out.write(meta)!
	zero := []u8{len: sfs_align}
	mut at := i64(sfs_head + meta.len)
	if ents_off > at {
		out.write(zero[..int(ents_off - at)])!
	}
	ieee := crc32.new(crc32.ieee)
	mut ec := u32(0)
	mut offs := []i64{cap: sn.subs.len}
	mut soff := ents_off
	for si, s in sn.subs {
		n := i64(s.nbk) * sfp_bucket * 2
		offs << soff
		soff += sfs_up(n)
		chunk := 1 << 20
		if si == fold.host {
			// P25X: the host, block by block, each with its overflow entries
			added, fst, ec2 := sfb_walk(s, fold.mem, true, mut out, ec)!
			if s.n + added != fold.n || fst.len != fold.stash.len {
				return error('the fold changed between its passes')
			}
			ec = ec2
		} else if s.sf != unsafe { nil } {
			// a stored sub-table: copied from its file
			mut cb := []u8{len: chunk}
			for o := i64(0); o < n; o += chunk {
				m := if o + chunk < n { chunk } else { int(n - o) }
				if cold_pread(s.sf.fd, cb.data, m, s.foff + o) != m {
					return error('stored sub-table unreadable')
				}
				ec = ieee.update(ec, cb[..m])
				out.write(cb[..m])!
			}
		} else {
			raw := sfilt_bytes_view(s.ptr, int(n))
			for o := 0; o < int(n); o += chunk {
				e := if o + chunk < int(n) { o + chunk } else { int(n) }
				ec = ieee.update(ec, raw[o..e])
				out.write(raw[o..e])!
			}
		}
		pad := int(sfs_up(n) - n)
		if pad > 0 {
			ec = ieee.update(ec, zero[..pad])
			out.write(zero[..pad])!
		}
	}
	mut woff := i64(0)
	if wp != unsafe { nil } {
		// slice F3: the merged overflow, written as a stream in h32 order
		woff = soff
		n := i64(wp.wlen) * 8
		soff += sfs_up(n)
		mut m := sfw_merge_new(wp.mem, wp.st)
		mut buf := []u64{len: 1 << 16}
		mut bi := 0
		mut wpos := i64(0)
		mut prev := i64(-1)
		mut cnt := 0
		for {
			e := m.next()
			if e == 0 {
				break
			}
			ideal := i64(sfw_ideal(sfw_h32(e), wp.nslots))
			pos := if ideal > prev { ideal } else { prev + 1 }
			prev = pos
			cnt++
			for wpos <= pos {
				if bi == buf.len {
					raw := sfilt_bytes_view(buf.data, bi * 8)
					ec = ieee.update(ec, raw)
					out.write(raw)!
					bi = 0
				}
				buf[bi] = if wpos == pos { e } else { u64(0) }
				bi++
				wpos++
			}
		}
		if m.st.bad || cnt != wp.n || wpos != i64(wp.wlen) {
			return error('stored wide overflow changed under the write')
		}
		if bi > 0 {
			raw := sfilt_bytes_view(buf.data, bi * 8)
			ec = ieee.update(ec, raw)
			out.write(raw)!
		}
		pad := int(sfs_up(n) - n)
		if pad > 0 {
			ec = ieee.update(ec, zero[..pad])
			out.write(zero[..pad])!
		}
	}
	head = []u8{cap: sfs_head}
	head << (if sn.subs.any(!it.blk) { sfs_magic } else { sfs_magic_blk }).bytes()
	cold_put_u64(mut head, i64(sn.nkeys))
	cold_put_u64(mut head, i64(sn.sname.len))
	cold_put_u64(mut head, i64(sn.subs.len + if wp != unsafe { nil } { 1 } else { 0 }))
	cold_put_u64(mut head, i64(sn.hot_h.len))
	cold_put_u64(mut head, i64(meta.len))
	cold_put_u64(mut head, ents_off)
	cold_put_u64(mut head, ents_len)
	head << sfilt_names_digest(sn.covered)
	sfilt_put_u32(mut head, crc32.sum(meta))
	sfilt_put_u32(mut head, ec)
	for head.len < sfs_head {
		head << u8(0)
	}
	out.seek(0, .start)!
	out.write(head)!
	out.seek(0, .end)!
	mut tr := []u8{cap: 4}
	sfilt_put_u32(mut tr, crc32.sum(head[..104]))
	out.write(tr)!
	if wp != unsafe { nil } {
		return SfsOut{
			offs:   offs
			bytes:  ents_len
			woff:   woff
			wslots: wp.nslots
			wlen:   wp.wlen
			wn:     wp.n
		}
	}
	if fold.host >= 0 {
		stdatomic.add_u64(&g_sfs_folds, 1)
		return SfsOut{
			offs:   offs
			bytes:  ents_len
			folded: true
			fhost:  fold.host
			fstash: fold.stash.clone()
			fn_:    fold.n
		}
	}
	return SfsOut{
		offs:  offs
		bytes: ents_len
	}
}

// sfs_write_image lands the image (temp, rename) and removes the older
// stored tables and the key files of the levels it covers (or gone)
struct SfsLanded {
	out  SfsOut
	path string
}

fn sfs_write_image(sn SfsSnap, dir string, prefix string, gen int) ?SfsLanded {
	pre := prefix + sfs_tag
	path := os.join_path(dir, pre + '${gen:08}')
	tmp := path + '.tmp.${os.getpid()}'
	so := sfs_stream(sn, tmp) or {
		os.rm(tmp) or {}
		return none
	}
	os.mv(tmp, path) or {
		os.rm(tmp) or {}
		return none
	}
	stdatomic.add_u64(&g_sfs_writes, 1)
	kp := prefix + sfilt_keys_tag
	mut cov := map[string]bool{}
	for nm in sn.covered {
		cov[nm] = true
	}
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(kp) {
			if e.contains('.tmp') {
				continue
			}
			lvl := e[kp.len..]
			if lvl in cov || !os.exists(os.join_path(dir, lvl)) {
				os.rm(os.join_path(dir, e)) or {}
			}
			continue
		}
		if e.starts_with(pre) && !e.contains('.tmp') && sfilt_gen_of(e[pre.len..]) < gen {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
	return SfsLanded{
		out:  so
		path: path
	}
}

// sfs_write — the image now (a clean close); the caller holds the op-lock
fn sfs_write(mut f StackFilter, dir string, prefix string) {
	sn := sfs_snap(mut f) or { return }
	f.gen++
	f.written = f.covered.len
	f.fresh = 0
	f.wdg = sfilt_names_digest(f.covered)
	sfs_write_image(sn, dir, prefix, f.gen) or {}
	sfs_snap_drop(sn)
}

// sfs_write_bg — the image in the background (an adopt whose write is due)
fn sfs_write_bg(mut f StackFilter, dir string, prefix string) {
	sn := sfs_snap(mut f) or { return }
	f.gen++
	f.written = f.covered.len
	f.fresh = 0
	f.wdg = sfilt_names_digest(f.covered)
	gen := f.gen
	// P18X-REGROW: the next adopt takes the image's sub-tables (swap)
	mut sw := &SfsSwap{
		src:  sn.src
		wsrc: sn.wsrc
	}
	mut t := f.pt
	t.swap = sw
	C.atomic_fetch_add_u64(voidptr(&g_sfopen.bg), 1)
	spawn fn (sn SfsSnap, dir string, prefix string, gen int, mut sw SfsSwap) {
		if r := sfs_write_image(sn, dir, prefix, gen) {
			sw.offs = r.out.offs
			sw.path = r.path
			sw.bytes = r.out.bytes
			sw.woff = r.out.woff
			sw.wslots = r.out.wslots
			sw.wlen = r.out.wlen
			sw.wn = r.out.wn
			// a merge with no entry writes no overflow: nothing to swap in
			if r.out.wslots == 0 && !r.out.folded {
				sw.wsrc = []&SfpSub{}
			}
			sw.folded = r.out.folded
			sw.fhost = r.out.fhost
			sw.fstash = r.out.fstash.clone()
			sw.fn_ = r.out.fn_
			sw.ok = r.out.offs.len == sw.src.len
		}
		sfs_snap_drop(sn)
		stdatomic.store_u64(&sw.done, 1)
		C.atomic_fetch_sub_u64(voidptr(&g_sfopen.bg), 1)
	}(sn, dir, prefix, gen, mut sw)
}

fn sfs_reject(why string) {
	stdatomic.add_u64(&g_sfs_rejects, 1)
	g_sfs_reject_why = why
}

// sfs_read — the stored table at `path` when it is whole and its digest names
// a prefix of `capped`: its sub-tables read from the file, held open (no
// entry in memory), the slots and hot keys rebuilt, a fresh sub-table for
// the next adds
fn sfs_read(path string, capped []string) ?&StackFilter {
	$if big_endian || windows {
		return none
	}
	size := i64(os.file_size(path))
	if size < sfs_head + 4 {
		sfs_reject('#1 ' + path)
		return none
	}
	mut fh := os.open(path) or { return none }
	defer {
		fh.close()
	}
	mut head := []u8{len: sfs_head}
	if !sfilt_read_full(mut fh, &u8(head.data), sfs_head) || (head[..8].bytestr() != sfs_magic
		&& head[..8].bytestr() != sfs_magic_blk) {
		sfs_reject('#2 ' + path)
		return none
	}
	blk := head[..8].bytestr() == sfs_magic_blk
	nkeys := cold_u64(head, 8)
	nslots := cold_u64(head, 16)
	nsubs := cold_u64(head, 24)
	nhot := cold_u64(head, 32)
	meta_len := cold_u64(head, 40)
	ents_off := cold_u64(head, 48)
	ents_len := cold_u64(head, 56)
	if nkeys < 0 || nslots < 0 || nslots > sfp_max_slots || nsubs < 0 || nsubs > 64 || nhot < 0
		|| meta_len < 0 || ents_off != sfs_up(sfs_head + meta_len) || ents_len < 0
		|| size != ents_off + ents_len + 4 {
		sfs_reject('#3 ' + path)
		return none
	}
	mut tr := []u8{len: 4}
	fh.seek(size - 4, .start) or { return none }
	if !sfilt_read_full(mut fh, &u8(tr.data), 4) || sfilt_u32(tr, 0) != crc32.sum(head[..104]) {
		sfs_reject('#4 ' + path)
		return none
	}
	dg := head[64..96]
	mut n := capped.len
	for n > 0 && sfilt_names_digest(capped[..n]) != dg {
		n--
	}
	if n == 0 {
		sfs_reject(
			'#5 digest names no prefix of the ${capped.len} capped (image names ${nslots} slots): ' + path)
		return none
	}
	fh.seek(sfs_head, .start) or { return none }
	mut meta := []u8{len: int(meta_len)}
	if meta_len > 0 && !sfilt_read_full(mut fh, &u8(meta.data), meta.len) {
		sfs_reject('#6 ' + path)
		return none
	}
	if crc32.sum(meta) != sfilt_u32(head, 96) {
		sfs_reject('#7 ' + path)
		return none
	}
	// the entries' CRC by a streaming read (the mapping's pages stay untouched)
	fh.seek(ents_off, .start) or { return none }
	ieee := crc32.new(crc32.ieee)
	mut ec := u32(0)
	mut buf := []u8{len: 1 << 20}
	mut left := ents_len
	for left > 0 {
		m := if left < buf.len { int(left) } else { buf.len }
		if !sfilt_read_full(mut fh, &u8(buf.data), m) {
			sfs_reject('#8 ' + path)
			return none
		}
		ec = ieee.update(ec, buf[..m])
		left -= m
	}
	unsafe { buf.free() }
	if ec != sfilt_u32(head, 100) {
		sfs_reject('#9 ' + path)
		return none
	}
	// the meta
	mut t := &SfpTable{
		rng:   0x9e3779b97f4a7c15
		nkeys: int(nkeys)
	}
	mut at := 0
	for _ in 0 .. nslots {
		if at + 20 > meta.len {
			sfs_reject('#10 ' + path)
			return none
		}
		ord := u64(cold_u64(meta, at))
		cnt := int(cold_u64(meta, at + 8))
		nl := int(sfilt_u32(meta, at + 16))
		at += 20
		if nl < 0 || at + nl > meta.len {
			sfs_reject('#11 ' + path)
			return none
		}
		nm := meta[at..at + nl].bytestr()
		at += nl
		t.slot_of[nm] = t.sname.len
		t.sname << nm
		t.sord << ord
		t.scount << cnt
	}
	for _ in 0 .. nhot {
		if at + 16 > meta.len {
			sfs_reject('#12 ' + path)
			return none
		}
		t.hot[u64(cold_u64(meta, at))] = int(cold_u64(meta, at + 8))
		at += 16
	}
	mut nbks := []u64{}
	mut ns := []int{}
	mut stashes := [][]u64{}
	mut wlens := []u64{} // slice F3: places written of a wide overflow, 0 = cuckoo
	mut want := i64(0)
	for _ in 0 .. nsubs {
		if at + 24 > meta.len {
			sfs_reject('#13 ' + path)
			return none
		}
		nbk := u64(cold_u64(meta, at))
		cnt := int(cold_u64(meta, at + 8))
		nst := int(cold_u64(meta, at + 16))
		at += 24
		if nbk & sfs_wide_flag != 0 {
			ws := nbk & ~sfs_wide_flag
			wl := u64(nst)
			if ws == 0 || ws > u64(1) << 34 || wl == 0 || wl > u64(1) << 35 || cnt <= 0 {
				sfs_reject('#14w ' + path)
				return none
			}
			nbks << ws
			ns << cnt
			stashes << []u64{}
			wlens << wl
			want += sfs_up(i64(wl) * 8)
			continue
		}
		if nbk == 0 || nbk > u64(1) << 34 || nst < 0 || at + 8 * nst > meta.len
			|| (blk && nbk % sfp_blk != 0) {
			sfs_reject('#14 ' + path)
			return none
		}
		mut st := []u64{cap: nst}
		for _ in 0 .. nst {
			st << u64(cold_u64(meta, at))
			at += 8
		}
		nbks << nbk
		ns << cnt
		stashes << st
		wlens << 0
		want += sfs_up(i64(nbk) * sfp_bucket * 2)
	}
	if at != meta.len || want != ents_len {
		sfs_reject('#15 ' + path)
		return none
	}
	// the entries stay in the file: held open, read a bucket at a time
	mut keep := os.open(path) or {
		sfs_reject('#16 ' + path)
		return none
	}
	sf := &SfsFile{
		fd:    keep.fd
		bytes: u64(ents_len)
		refs:  u64(nsubs)
		id:    sfs_file_id()
	}
	t.stored = ents_len
	stdatomic.add_u64(&g_sfs_stored, int(ents_len))
	mut off := ents_off
	for k in 0 .. int(nsubs) {
		if wlens[k] > 0 {
			t.subs << &SfpSub{
				wide: true
				nbk:  nbks[k]
				n:    ns[k]
				wlen: wlens[k]
				sf:   sf
				foff: off
			}
			off += sfs_up(i64(wlens[k]) * 8)
			continue
		}
		nent := int(nbks[k] * sfp_bucket)
		t.subs << &SfpSub{
			nbk:   nbks[k]
			n:     ns[k]
			stash: stashes[k]
			sf:    sf
			foff:  off
			blk:   blk
		}
		off += sfs_up(i64(nent) * 2)
	}
	if nsubs == 0 {
		keep.close()
	}
	// slice F3: the wide overflow takes the next adds
	t.subs << sfp_wide_new(sfw_first_bytes())
	stdatomic.add_u64(&g_sfs_opens, 1)
	mut f := &StackFilter{
		pt:       t
		capacity: max_int
		nkeys:    int(nkeys)
	}
	for nm in capped[..n] {
		f.covered << nm
		f.cov[nm] = true
	}
	f.wdg = dg.clone()
	f.written = n
	return f
}

// sfs_open — the stack's filter at open from its newest stored table, or
// one walked from the capped levels (`build`) when none is usable; the
// generation goes on from the newest image either way
fn sfs_open(dir string, prefix string, capped []string, build fn () &StackFilter, what string) &StackFilter {
	t0 := time.now()
	name, gen := sfilt_newest(dir, prefix + sfs_tag)
	mut f := unsafe { &StackFilter(nil) }
	if name != '' {
		if g := sfs_read(os.join_path(dir, name), capped) {
			f = g
		}
	}
	took := f != unsafe { nil }
	if !took {
		f = build()
		f.rebuilt = true
	}
	f.gen = gen
	if sfopen_trace {
		eprintln('cx store: ${what} stored precise table open ${capped.len} capped ${if took {
			'image'
		} else {
			'walked'
		}} ${time.since(t0).milliseconds()} ms: ${sfs_stats_line()}')
	}
	return f
}

// sfs_keys_cover — a newly covered level's keys from its key file (CXSFK001,
// written when the level was first covered; whole and naming the level's CRC
// and key count, else false and the caller walks the level): the table's slot
// for the level opens first (the order the caller set), so every key names it
fn sfs_keys_cover(mut f StackFilter, name string, sum string, count int) bool {
	f.begin(name)
	return sfilt_keys_cover(mut f, f.kdir, f.kpre, name, sum, count)
}
