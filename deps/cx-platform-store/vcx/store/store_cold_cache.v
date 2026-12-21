@[has_globals]
module store

import os
import sync
import sync.stdatomic
import cxstore

// store_cold_cache.v — the cold block cache (cx-private#2037, DESIGN-2037 M1).
//
// A cold level's point lookups (the alias and doc binary searches, the
// lineage head, the level filters, the footer index) read the image's checked
// blocks by pread into ONE bounded cache and touch no mapping. Through a
// mapping every page a lookup touched stayed in the process's resident set
// until the next renewal remapped the image: W2 (64 writers, 10,000,000
// aggregates) held ~2.2 GB of mapped cold pages against a 505 MB footprint.
// Read by pread, the file's pages are the OS cache's, which no process's RSS
// counts, and the process holds at most `cold-cache-mb` of blocks (32 MiB by
// default) — RocksDB's shape: a block cache bounded by an option.
//
// A block is the image's own CRC block (4 KiB; 64 KiB in an image written
// before cx-platform-store#15's levels), checked against its CRC each time it
// is read from the file. The cache is process-wide, in shards of their own
// lock, each evicting by a clock; a reader copies the bytes it needs out under
// the shard's lock, so an eviction never frees a block a reader still reads.
// Scans (the stack filter's walks, the merges) read a mapping of their own
// that they drop when they end (walk_view / walk_end).

const cold_cache_shards = 16

struct ColdCacheEnt {
mut:
	key u64 // (image id << 32) | block; 0 = an empty slot
	buf voidptr
	n   int
	ref bool
}

@[heap]
struct ColdCacheShard {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	slots map[u64]int
	ents  []ColdCacheEnt
	free  []int
	hand  int
	bytes i64
}

__global (
	g_cold_cache       []&ColdCacheShard
	g_cold_cache_bytes u64 // the bytes of blocks the shards hold
	g_cold_cache_reads u64 // blocks read from the files
	g_cold_image_ids   u64
	// DESIGN-2037 M1 (A) counters: block fetches through the cache, preads,
	// evictions, cread calls (lock rounds), appends, first touches
	g_cold_fetches     u64
	g_cold_preads      u64
	g_cold_evicts      u64
	g_cold_creads      u64
	g_cold_appends     u64
	g_cold_touches     u64
	g_cold_stats_hook  u64
	g_cold_locks       u64 // shard lock rounds (copy_hit / put)
	g_cold_allocs      u64 // cached reads copied to the heap (cbytes)
	g_cold_fdless_opens u64 // block reads by open, pread, close (past the fd budget)
	g_cold_view_reads   u64 // blocks scan views read into their own buffers
	// cx-private#2037 P19X (CX_2037_MHOLD): scan-view buffers malloc'd, and
	// the switch (0 not read yet, 1 off, 2 on)
	g_cold_view_mallocs u64
	g_cold_view_mbytes  u64 // their bytes
	g_cold_mhold        u64
	// the READ of design-private2037q 19:11: views live at once (now, max), and
	// a stack's scan views (calls, levels viewed, their images' bytes; max)
	g_cold_views_live     u64
	g_cold_views_live_max u64
	g_cold_scans          u64
	g_cold_scan_levels    u64
	g_cold_scan_levels_mx u64
	g_cold_scan_bytes     u64
	g_cold_scan_bytes_mx  u64
)

// cold_view_held_bytes — the bytes of view buffers held between walks now
fn cold_view_held_bytes() u64 {
	return u64(C.cx_vpool_held_now())
}

// cold_max_u64 raises `*p` to `v` when `v` is larger
fn cold_max_u64(p &u64, v u64) {
	for {
		mut m := stdatomic.load_u64(p)
		if v <= m || C.atomic_compare_exchange_strong_u64(p, &m, v) {
			return
		}
	}
}

// cold_note_scan counts a stack's scan view: `n` levels viewed, `b` bytes of
// their images (the READ: views live at once in one merge)
fn cold_note_scan(n int, b i64) {
	stdatomic.add_u64(&g_cold_scans, 1)
	stdatomic.add_u64(&g_cold_scan_levels, n)
	stdatomic.add_u64(&g_cold_scan_bytes, int(b))
	cold_max_u64(&g_cold_scan_levels_mx, u64(n))
	cold_max_u64(&g_cold_scan_bytes_mx, u64(b))
}

// cold_note_view counts a view made (true) or ended (false)
fn cold_note_view(made bool) {
	if made {
		n := stdatomic.add_u64(&g_cold_views_live, 1)
		cold_max_u64(&g_cold_views_live_max, n)
	} else {
		stdatomic.sub_u64(&g_cold_views_live, 1)
	}
}

// cold_view_read_line — the READ's fields for the CX_COLD_STATS line
fn cold_view_read_line() string {
	sc := stdatomic.load_u64(&g_cold_scans)
	d := if sc > 0 { f64(sc) } else { 1.0 }
	return 'mhold=${if cold_mhold_on() { 1 } else { 0 }} views-live-max=${stdatomic.load_u64(&g_cold_views_live_max)} scans=${sc} scan-levels-mean=${f64(stdatomic.load_u64(&g_cold_scan_levels)) / d:.1f} scan-levels-max=${stdatomic.load_u64(&g_cold_scan_levels_mx)} scan-bytes-mean=${f64(stdatomic.load_u64(&g_cold_scan_bytes)) / d:.0f} scan-bytes-max=${stdatomic.load_u64(&g_cold_scan_bytes_mx)} view-mallocs=${cold_view_mallocs()} view-malloc-bytes=${cold_view_mbytes()} view-held-bytes=${cold_view_held_bytes()}'
}

// cold_mhold_on — CX_2037_MHOLD (cx-private#2037 P19X): on unless set to 0 (landing default),
// read once a process: the scan views' 2 MiB buffers held and reused
fn cold_mhold_on() bool {
	mut st := stdatomic.load_u64(&g_cold_mhold)
	if st == 0 {
		st = if os.getenv('CX_2037_MHOLD') != '0' { u64(2) } else { u64(1) }
		stdatomic.store_u64(&g_cold_mhold, st)
	}
	return st == 2
}

// cold_mhold_set sets CX_2037_MHOLD for this process (tests)
fn cold_mhold_set(on bool) {
	stdatomic.store_u64(&g_cold_mhold, if on { u64(2) } else { u64(1) })
}

// cold_view_mbytes — the bytes of the scan-view buffers malloc'd so far
fn cold_view_mbytes() u64 {
	return stdatomic.load_u64(&g_cold_view_mbytes)
}

// cold_view_mallocs — the scan-view buffers malloc'd so far
fn cold_view_mallocs() u64 {
	return stdatomic.load_u64(&g_cold_view_mallocs)
}

fn cold_cache_locks() u64 {
	return stdatomic.load_u64(&g_cold_locks)
}

fn cold_cache_allocs() u64 {
	return stdatomic.load_u64(&g_cold_allocs)
}

fn cold_cache_fetches() u64 {
	return stdatomic.load_u64(&g_cold_fetches)
}

// cold_stats_arm hooks, once and when CX_COLD_STATS is set, the one line the
// process prints at its exit: the cache's fetches / misses / preads /
// evictions / cread calls an append and a first touch (DESIGN-2037 M1 (A))
fn cold_stats_arm() {
	if stdatomic.load_u64(&g_cold_stats_hook) != 0 {
		return
	}
	if stdatomic.add_u64(&g_cold_stats_hook, 1) != 1 {
		return
	}
	if os.getenv('CX_COLD_STATS') != '' {
		kidx_count_arm()
		g_sfp_count = true
		g_wl_stat = true
		at_exit(cold_stats_print) or {}
	}
}

fn cold_stats_print() {
	a := stdatomic.load_u64(&g_cold_appends)
	t := stdatomic.load_u64(&g_cold_touches)
	f := stdatomic.load_u64(&g_cold_fetches)
	m := stdatomic.load_u64(&g_cold_cache_reads)
	p := stdatomic.load_u64(&g_cold_preads)
	e := stdatomic.load_u64(&g_cold_evicts)
	c := stdatomic.load_u64(&g_cold_creads)
	da := if a > 0 { f64(a) } else { 1.0 }
	dt := if t > 0 { f64(t) } else { 1.0 }
	eprintln('cold-stats appends=${a} touches=${t} fetches=${f} misses=${m} preads=${p} evicts=${e} creads=${c} cache-bytes=${stdatomic.load_u64(&g_cold_cache_bytes)} per-append: fetches=${f64(f) / da:.2f} misses=${f64(m) / da:.2f} preads=${f64(p) / da:.2f} evicts=${f64(e) / da:.2f} creads=${f64(c) / da:.2f} per-touch: fetches=${f64(f) / dt:.2f} misses=${f64(m) / dt:.2f} preads=${f64(p) / dt:.2f} creads=${f64(c) / dt:.2f} fpin-bytes=${stdatomic.load_u64(&g_cold_fpin_bytes)} fpin-over=${stdatomic.load_u64(&g_cold_fpin_over)} c1=${cold_c1_on()} cevict-drops=${cold_cevict_drops()} sfprec=${if sfp_switch() { 1 } else { 0 }} covered-level-reads=${stdatomic.load_u64(&g_sfp_level_reads)} covered-level-reads-per-append=${f64(stdatomic.load_u64(&g_sfp_level_reads)) / da:.2f} sfprec-bytes=${stdatomic.load_u64(&g_sfp_bytes)} sfoff=${if sfp_off() { 1 } else { 0 }} fpin-probes=${stdatomic.load_u64(&g_fpin_probes)} fpin-probes-per-append=${f64(stdatomic.load_u64(&g_fpin_probes)) / da:.2f} dead-searches=${stdatomic.load_u64(&g_cold_dead_searches)} dead-filter-bytes=${stdatomic.load_u64(&g_cold_ddf_mem)} c5sf=${if cold_c5sf_on() { 1 } else { 0 }} amaybe-calls-per-append=${f64(stdatomic.load_u64(&g_amaybe_calls)) / da:.2f} amaybe-probes-per-append=${f64(stdatomic.load_u64(&g_amaybe_probes)) / da:.2f} claims-lost=${stdatomic.load_u64(&g_cold_claims_lost)} ${sfs_stats_line()} rec-arena-bytes=${cxstore.rec_arena_bytes()}')
	eprintln(kidx_stats_line())
	eprintln('cold-views ${cold_view_read_line()}')
	eprintln(store_wl_stats_line(a))
	eprintln(store_wl_sites_line(a))
	eprintln(store_wl_steps_line(a))
	eprintln(store_ap_steps_line(a))
	eprintln(store_gc_steps_line())
	eprintln(store_p2b_steps_line())
	eprintln(cxstore.leadio_stats_line())
}

fn cold_cache_new() []&ColdCacheShard {
	mut out := []&ColdCacheShard{cap: cold_cache_shards}
	for _ in 0 .. cold_cache_shards {
		out << &ColdCacheShard{}
	}
	return out
}

// cold_cache_bytes — the bytes of blocks the cache holds.
fn cold_cache_bytes() i64 {
	return i64(stdatomic.load_u64(&g_cold_cache_bytes))
}

// cold_cache_reads — the blocks the cache has read from image files.
fn cold_cache_reads() u64 {
	return stdatomic.load_u64(&g_cold_cache_reads)
}

fn cold_image_id() u64 {
	return stdatomic.add_u64(&g_cold_image_ids, 1)
}

@[inline]
fn cold_cache_shard(key u64) &ColdCacheShard {
	h := (key * 0x9e3779b97f4a7c15) >> 60
	return g_cold_cache[int(h) % cold_cache_shards]
}

// copy_hit copies [lo, lo+n) of the cached block `key` into `dst`; false when
// the block is not cached. Under the shard's lock.
fn (mut sh ColdCacheShard) copy_hit(key u64, lo int, n int, dst &u8) bool {
	stdatomic.add_u64(&g_cold_locks, 1)
	sh.mu.lock()
	i := sh.slots[key] or {
		sh.mu.unlock()
		return false
	}
	sh.ents[i].ref = true
	unsafe { vmemcpy(dst, &u8(sh.ents[i].buf) + lo, n) }
	sh.mu.unlock()
	return true
}

// evict_to drops blocks by the clock until the shard holds <= `cap` bytes:
// a block read since the hand last passed it is passed once more. Under the
// shard's lock. With `keep`, the first dropped buffer of a whole block
// (cold_block bytes) is not freed but answered, for the caller's next miss
// to read into (cx-private#2037 S1b: a free per eviction and a malloc per
// miss left libmalloc's freed pages resident outside the footprint, +53 MB
// over 1 M lookups); nil when none.
fn (mut sh ColdCacheShard) evict_to(cap i64, keep bool) voidptr {
	mut kept := unsafe { voidptr(nil) }
	// the clock: a block read since the hand last passed it is passed once more
	for sh.bytes > cap && sh.ents.len > 0 {
		if sh.hand >= sh.ents.len {
			sh.hand = 0
		}
		h := sh.hand
		if sh.ents[h].key != 0 {
			if sh.ents[h].ref {
				sh.ents[h].ref = false
			} else {
				en := sh.ents[h].n
				sh.slots.delete(sh.ents[h].key)
				if keep && kept == unsafe { nil } && en == cold_block {
					kept = sh.ents[h].buf
				} else {
					unsafe { C.free(sh.ents[h].buf) }
				}
				sh.bytes -= i64(en)
				stdatomic.sub_u64(&g_cold_cache_bytes, en)
				sh.ents[h] = ColdCacheEnt{}
				sh.free << h
				stdatomic.add_u64(&g_cold_evicts, 1)
			}
		}
		sh.hand++
	}
	return kept
}

// cold_cache_trim evicts every shard down to its share of the bound (a
// lowered cold-cache-mb takes effect at once)
fn cold_cache_trim() {
	cap := g_cold_cache_cap / cold_cache_shards
	for mut sh in g_cold_cache {
		sh.mu.lock()
		sh.evict_to(if cap > 0 { cap } else { 0 }, false)
		sh.mu.unlock()
	}
}

// put caches the block `key` (its `n` bytes at `buf`, which the cache then
// owns) and copies [lo, lo+cn) of it into `dst`; another reader's copy of the
// same block, put first, is used and `buf` freed. A block over the shard's
// share of the bound is not kept. Answers a whole-block buffer the cache let
// go of (an evicted block's, or `buf` itself when not kept) for the caller's
// next miss, or nil.
fn (mut sh ColdCacheShard) put(key u64, buf voidptr, n int, lo int, cn int, dst &u8) voidptr {
	cap := g_cold_cache_cap / cold_cache_shards
	stdatomic.add_u64(&g_cold_locks, 1)
	sh.mu.lock()
	if i := sh.slots[key] {
		sh.ents[i].ref = true
		unsafe { vmemcpy(dst, &u8(sh.ents[i].buf) + lo, cn) }
		sh.mu.unlock()
		return cold_spare_or_free(buf, n)
	}
	unsafe { vmemcpy(dst, &u8(buf) + lo, cn) }
	if i64(n) > cap {
		sh.mu.unlock()
		return cold_spare_or_free(buf, n)
	}
	kept := sh.evict_to(cap - i64(n), true)
	ent := ColdCacheEnt{
		key: key
		buf: buf
		n:   n
		ref: false
	}
	mut at := 0
	if sh.free.len > 0 {
		at = sh.free.pop()
		sh.ents[at] = ent
	} else {
		at = sh.ents.len
		sh.ents << ent
	}
	sh.slots[key] = at
	sh.bytes += i64(n)
	stdatomic.add_u64(&g_cold_cache_bytes, n)
	sh.mu.unlock()
	return kept
}

// cold_spare_or_free answers `buf` when it is a whole block's (the caller's
// next miss reads into it), else frees it and answers nil.
fn cold_spare_or_free(buf voidptr, n int) voidptr {
	if n == cold_block {
		return buf
	}
	unsafe { C.free(buf) }
	return unsafe { nil }
}

// The thread's scratch (DESIGN-2037 addendum 4, M1 (B)): the one block a
// thread last fetched, copied whole out of the cache under ONE shard lock, so
// a lookup's accessors (u16 / u32 / u64 / cmp) inside that block take no lock
// and copy nothing to the heap. A block's bytes never change and an image id
// is never reused, so the scratch never answers for a closed image's block.
// Two slots, the one read least recently refilled: a search's index block
// and its record block both stay (M1 (B1) (iii)). Each grows to the largest
// block a thread reads (4 KiB; 64 KiB in a v1 image), the thread's for life.
@[thread_local]
__global (
	g_cold_tl_key  u64
	g_cold_tl_ok   bool
	g_cold_tl_buf  voidptr
	g_cold_tl_cap  int
	g_cold_tl_key2 u64
	g_cold_tl_ok2  bool
	g_cold_tl_buf2 voidptr
	g_cold_tl_cap2 int
	g_cold_tl_mru  int // the slot read last: 0 or 1
	// a whole block's buffer the cache let go of (S1b): the thread's next
	// miss of a whole block reads into it instead of a malloc
	g_cold_tl_spare voidptr
	// a visit's walk on this thread (cold_nofill_enter): a missed block is read into the
	// scratch and not kept in the cache (https://github.com/cx-home/cx-platform-store/issues/171)
	g_cold_tl_nofill int
)

// cold_nofill_enter / cold_nofill_exit bracket a walk that reads each block once (the
// column cache's visit): its misses do not fill the cache, which keeps what point lookups
// read again (https://github.com/cx-home/cx-platform-store/issues/171)
fn cold_nofill_enter() {
	g_cold_tl_nofill++
}

fn cold_nofill_exit() {
	if g_cold_tl_nofill > 0 {
		g_cold_tl_nofill--
	}
}

// cblock answers the thread's scratch holding block `b` of a cached image
// (its first byte), fetching it from the cache — or by pread on a miss,
// checked against its CRC — only when the scratch holds another block.
fn (im &ColdImage) cblock(b int) &u8 {
	if im.view {
		return im.vblock(b)
	}
	key := (im.id << 32) | u64(b)
	if g_cold_tl_ok && g_cold_tl_key == key {
		g_cold_tl_mru = 0
		return unsafe { &u8(g_cold_tl_buf) }
	}
	if g_cold_tl_ok2 && g_cold_tl_key2 == key {
		g_cold_tl_mru = 1
		return unsafe { &u8(g_cold_tl_buf2) }
	}
	stdatomic.add_u64(&g_cold_fetches, 1)
	if g_kidx_count {
		kidx_note_fetch()
	}
	bend := if (b + 1) * im.bs < im.body { (b + 1) * im.bs } else { im.body }
	bn := bend - b * im.bs
	slot := 1 - g_cold_tl_mru
	if slot == 0 {
		if g_cold_tl_cap < bn {
			if g_cold_tl_buf != unsafe { nil } {
				unsafe { C.free(g_cold_tl_buf) }
			}
			g_cold_tl_cap = if bn > cold_block { bn } else { cold_block }
			g_cold_tl_buf = unsafe { C.malloc(usize(g_cold_tl_cap)) }
		}
		g_cold_tl_ok = false
	} else {
		if g_cold_tl_cap2 < bn {
			if g_cold_tl_buf2 != unsafe { nil } {
				unsafe { C.free(g_cold_tl_buf2) }
			}
			g_cold_tl_cap2 = if bn > cold_block { bn } else { cold_block }
			g_cold_tl_buf2 = unsafe { C.malloc(usize(g_cold_tl_cap2)) }
		}
		g_cold_tl_ok2 = false
	}
	mut dst := unsafe { &u8(g_cold_tl_buf) }
	if slot == 1 {
		dst = unsafe { &u8(g_cold_tl_buf2) }
	}
	mut sh := cold_cache_shard(key)
	if !sh.copy_hit(key, 0, bn, dst) {
		mut buf := unsafe { &u8(nil) }
		if bn == cold_block && g_cold_tl_spare != unsafe { nil } {
			buf = unsafe { &u8(g_cold_tl_spare) }
			g_cold_tl_spare = unsafe { nil }
		} else {
			buf = unsafe { &u8(C.malloc(usize(bn))) }
		}
		if im.cpread(buf, bn, i64(b) * i64(im.bs)) != bn {
			unsafe { C.free(buf) }
			panic('cx store: checkpoint image ${im.path}: block ${b} does not read — restore the store')
		}
		stdatomic.add_u64(&g_cold_cache_reads, 1)
		stdatomic.add_u64(&g_cold_preads, 1)
		if g_kidx_count {
			kidx_note_pread()
		}
		want := u32(cold_u32_at(im.tabd, 4 * b))
		if cxstore.crc32_ieee(unsafe { cold_bytes_view(buf, bn) }) != want {
			unsafe { C.free(buf) }
			panic('cx store: checkpoint image ${im.path} is corrupt (block ${b} fails its CRC-32) — restore the store')
		}
		unsafe {
			im.okp[b] = 1
		}
		if g_cold_tl_nofill > 0 {
			unsafe { vmemcpy(dst, buf, bn) }
			if bn == cold_block && g_cold_tl_spare == unsafe { nil } {
				g_cold_tl_spare = buf
			} else {
				unsafe { C.free(buf) }
			}
		} else {
			back := sh.put(key, buf, bn, 0, bn, dst)
			if back != unsafe { nil } {
				if g_cold_tl_spare == unsafe { nil } {
					g_cold_tl_spare = back
				} else {
					unsafe { C.free(back) }
				}
			}
		}
	}
	if slot == 0 {
		g_cold_tl_key = key
		g_cold_tl_ok = true
	} else {
		g_cold_tl_key2 = key
		g_cold_tl_ok2 = true
	}
	g_cold_tl_mru = slot
	return dst
}

// cspan — a pointer to [off, off+n) of a cached image in the thread's
// scratch when the range lies in one block; valid until the thread's next
// cached read. none when it crosses a block.
@[inline]
fn (im &ColdImage) cspan(off int, n int) ?&u8 {
	b := off / im.bs
	if n <= 0 || (off + n - 1) / im.bs != b {
		return none
	}
	p := im.cblock(b)
	return unsafe { p + (off - b * im.bs) }
}

// cread copies the image's bytes [off, off+n) into `dst` through the
// thread's scratch, block by block.
fn (im &ColdImage) cread(off int, n int, dst &u8) {
	mut o := off
	mut d := unsafe { &u8(dst) }
	end := off + n
	stdatomic.add_u64(&g_cold_creads, 1)
	for o < end {
		b := o / im.bs
		lo := o - b * im.bs
		bend := if (b + 1) * im.bs < im.body { (b + 1) * im.bs } else { im.body }
		cn := if end < bend { end - o } else { bend - o }
		p := im.cblock(b)
		unsafe { vmemcpy(d, p + lo, cn) }
		o += cn
		unsafe {
			d = d + cn
		}
	}
}

// cold_bytes_view — `n` bytes at `p` as an array that does not own them
@[unsafe]
fn cold_bytes_view(p &u8, n int) []u8 {
	// P23X (CX_2037_CKLEAN): the header alone, no collected block — `[]u8{}`
	// allocated one at every call (9 B a cached span: 18 B a key compare of a
	// merge, 27 B a record it writes)
	if cklean_on() {
		mut v := unsafe { voidptr(p).vbytes(n) }
		v.flags.set(.nofree)
		return v
	}
	mut a := []u8{}
	unsafe {
		a.data = p
		a.len = n
		a.cap = n
		a.flags = .nofree
	}
	return a
}

@[inline]
fn cold_u32_at(p &u8, at int) int {
	return unsafe { int(u32(p[at]) | (u32(p[at + 1]) << 8) | (u32(p[at + 2]) << 16) | (u32(p[at + 3]) << 24)) }
}

// cblock_ok reads block `b` of a cached image from its file and checks it
// against its CRC (block_ok's answer: false = corrupt)
fn (im &ColdImage) cblock_ok(b int) bool {
	lo := b * im.bs
	hi := if lo + im.bs < im.body { lo + im.bs } else { im.body }
	buf := []u8{len: hi - lo}
	stdatomic.add_u64(&g_cold_preads, 1)
	if im.cpread(buf.data, buf.len, i64(lo)) != buf.len {
		return false
	}
	if cxstore.crc32_ieee(buf) != u32(cold_u32_at(im.tabd, 4 * b)) {
		return false
	}
	unsafe {
		im.okp[b] = 1
	}
	return true
}

// cbytes — [off, off+n) of a cached image, copied
fn (im &ColdImage) cbytes(off int, n int) []u8 {
	mut out := []u8{len: n}
	stdatomic.add_u64(&g_cold_allocs, 1)
	if n > 0 {
		im.cread(off, n, out.data)
	}
	return out
}

// cword — the little-endian n-byte (<= 8) value at `off` of a cached image
@[inline]
fn (im &ColdImage) cword(off int, n int) u64 {
	if p := im.cspan(off, n) {
		mut w := u64(0)
		for i in 0 .. n {
			w |= u64(unsafe { p[i] }) << (8 * i)
		}
		return w
	}
	mut b := [8]u8{}
	im.cread(off, n, &b[0])
	mut v := u64(0)
	for i in 0 .. n {
		v |= u64(b[i]) << (8 * i)
	}
	return v
}

// cold_image_cached opens the image at `path` (`size` bytes) for reads
// through the cache: its trailer and block table read by pread and checked
// against `want`, and its descriptor held for its life. None when the process
// holds every descriptor it keeps for images (cold_fd_max) or the file does
// not open (false): the image is then mapped, as before.
fn cold_image_cached(path string, size int, want string, what string) !(&ColdImage, bool) {
	$if windows {
		return &ColdImage{}, false
	}
	if g_cold_cache_cap <= 0 {
		return &ColdImage{}, false
	}
	// within the descriptor budget the image holds its descriptor; past it,
	// it opens its file for each block it misses (never a mapping for life)
	held := cold_fd_take()
	fd := cold_fd_open(path)
	if fd < 0 {
		if held {
			cold_fd_give()
		}
		return &ColdImage{}, false
	}
	mut im := &ColdImage{
		path:   path
		fd:     fd
		cached: true
		fdless: !held
		id:     cold_image_id()
	}
	mut tail := [16]u8{}
	if cold_pread(fd, &tail[0], 16, i64(size - 16)) != 16 {
		im.close()
		return error('${what} ${os.base(path)} is truncated (${size} bytes)')
	}
	t := u32(cold_u32_at(&tail[0], 12))
	nb := cold_u32_at(&tail[0], 8)
	mut body := i64(0)
	for i in 0 .. 8 {
		body |= i64(tail[i]) << (8 * i)
	}
	tab := i64(size) - 16 - 4 * i64(nb)
	mut bs := cold_block
	if i64(nb) == (body + cold_block_v1 - 1) / cold_block_v1 {
		bs = cold_block_v1
	}
	if nb < 1 || body < 8 || tab != body || i64(nb) != (body + bs - 1) / bs {
		im.close()
		return error('${what} ${os.base(path)} is malformed (trailer)')
	}
	tn := size - int(tab)
	im.tabd = unsafe { &u8(C.malloc(usize(tn))) }
	if cold_pread(fd, im.tabd, tn, tab) != tn {
		im.close()
		return error('${what} ${os.base(path)} is truncated (${size} bytes)')
	}
	got := cxstore.crc32_ieee(unsafe { cold_bytes_view(im.tabd, tn - 4) })
	if got != t || '${got:08x}' != want {
		im.close()
		return error('${what} ${os.base(path)} does not match the manifest (crc ${got:08x}, trailer ${t:08x}, manifest names ${want})')
	}
	im.body = int(body)
	im.tab = int(tab)
	im.nb = nb
	im.bs = bs
	im.fsize = size
	im.okp = unsafe { &u8(vcalloc(nb)) }
	// the header block, checked now (the open's own check)
	hn := if bs < im.body { bs } else { im.body }
	hb := []u8{len: hn}
	if cold_pread(fd, hb.data, hn, 0) != hn || cxstore.crc32_ieee(hb) != u32(cold_u32_at(im.tabd, 0)) {
		im.close()
		return error('${what} ${os.base(path)} does not match the manifest (block 0 CRC mismatch)')
	}
	unsafe {
		im.okp[0] = 1
	}
	if im.fdless {
		cold_fd_close(fd)
		im.fd = -1
	}
	return im, true
}

// cpread reads `n` bytes at `off` of a cached image's file: through its held
// descriptor, or — past the descriptor budget — one opened for this read.
fn (im &ColdImage) cpread(buf voidptr, n int, off i64) int {
	if !im.fdless {
		return cold_pread(im.fd, buf, n, off)
	}
	fd := cold_fd_open(im.path)
	if fd < 0 {
		return -1
	}
	stdatomic.add_u64(&g_cold_fdless_opens, 1)
	r := cold_pread(fd, buf, n, off)
	cold_fd_close(fd)
	return r
}

// cold_fdless_reads — the block reads cached images past the descriptor
// budget made by open, pread, close
fn cold_fdless_reads() u64 {
	return stdatomic.load_u64(&g_cold_fdless_opens)
}

// cold_count — one more on a DESIGN-2037 M1 (A) counter
@[inline]
fn cold_count(c &u64) {
	stdatomic.add_u64(c, 1)
}
