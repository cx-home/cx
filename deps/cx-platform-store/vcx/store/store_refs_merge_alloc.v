@[has_globals]
module store

import sync.stdatomic

// ── cx-platform-store#99 P3c: where a refs-level merge's bytes go ───────────
// The census's 'merges' phase (store_put_docs_alloc.v) holds the refs-level
// group merges (a job on a worker, store_columnar_merge_bg.v, or the commit's
// own) and the lineage-level merges. These counters split the refs-level
// merges' share, always on (a few reads a merge, none a record): the bytes of
// collected memory each part allocated, summed over every merge since the
// process started (monotone; a reader takes a baseline and subtracts).
//
//   setup    the job's snapshot of the stack (store_columnar_merge_spawn)
//   open     the job's stack view and its spill file (store_columnar_merge_work)
//   plan     the docs' and aliases' group plans (cold_group_plan)
//   maps     the record maps a level (cold_rec_map: a record's new offset)
//   joinout  the merged records' offsets, new flags and filter hashes
//   records  the record copies (cold_join_*_put) and the image they grow
//   dead     the erased set, the removals of lower refs, their sorted copies
//   tail     the sorted indexes, the filters, the header and the seal
//   land     the spill's landing and the rename
//   take     the commit's take of a finished job (store_columnar_merge_take)
__global (
	cold_merge_alloc [10]u64
)

const cma_setup = 0
const cma_open = 1
const cma_plan = 2
const cma_maps = 3
const cma_joinout = 4
const cma_records = 5
const cma_dead = 6
const cma_tail = 7
const cma_land = 8
const cma_take = 9
const cold_merge_alloc_names = ['setup', 'open', 'plan', 'maps', 'joinout', 'records', 'dead',
	'tail', 'land', 'take']

// cold_merge_lap charges the calling thread's bytes since `mark` to part
// `part` and answers the new mark (now)
@[inline]
fn cold_merge_lap(part int, mark u64) u64 {
	now := gc_thread_allocated()
	mut r := now - mark
	for r > u64(max_i32) {
		stdatomic.add_u64(&cold_merge_alloc[part], max_i32)
		r -= u64(max_i32)
	}
	stdatomic.add_u64(&cold_merge_alloc[part], int(r))
	return now
}

// cold_merge_alloc_snapshot — every part's count now
fn cold_merge_alloc_snapshot() []u64 {
	mut out := []u64{len: cold_merge_alloc_names.len}
	for i in 0 .. out.len {
		out[i] = stdatomic.load_u64(&cold_merge_alloc[i])
	}
	return out
}

// ── a group merge's working memory, held and reused (cx-platform-store#99 P3c) ──
// A group merge built, every merge, two group plans (a record map a level and
// the surviving anchors in key order), an output record map a level for the
// docs and for the aliases, and the merged records' offsets, flags and filter
// hashes — about 300 bytes of collected memory a document of the load,
// amortized. A local columnar table holds one ColdMergeScratch
// (ColState.merge_scr) that its merges reuse: one merge at a time uses it (a
// job on the worker, or the commit's own merge with no job in flight); its
// lists keep their room and are re-keyed in place.
@[heap]
struct ColdMergeScratch {
mut:
	dplan ColdGroupPlan
	aplan ColdGroupPlan
	dout  ColdJoinOut
	aout  ColdJoinOut
	douts []ColdRecMap
	aouts []ColdRecMap
	curs  []ColdGroupCur
	eq    []int
	off   []voidptr // this merge's blocks outside the collected heap (cold_off_block)
}

// cold_merge_spill_chunk — the bytes a refs merge's image keeps in memory
// before it writes whole blocks: its buffer is a collected allocation a
// merge (cold_spill_chunk, 1 MiB, was ~22 B a document of a load)
const cold_merge_spill_chunk = 1 << 18

// ── a big merge's lists live outside the collected heap (cx-platform-store#99 slice 6b) ──
// A held scratch kept the room of the largest merge so far — 18 MB after
// 480,000 documents and growing with the table (store_put_docs_live_99_test)
// — and the collector's goal is a multiple of what it marks. So a merge is
// one of two kinds, chosen once from its record count (cold_merge_group_to_s):
// a small one (under cold_scratch_big_recs records) works on the table's held
// scratch, all of it collected memory, reused; a big one works on a scratch
// of its own whose lists of cold_scratch_off_min bytes or more (ints,
// offsets, flags, hashes: no pointers) are taken with malloc at their exact
// size and freed at the merge's end (cold_merge_scratch_end). The held
// scratch is then bounded by the small merge's size, whatever the table's.
const cold_scratch_big_recs = 4096
const cold_scratch_off_min = i64(1) << 16
const cold_scratch_hold = i64(max_i64) // `om` of a merge that takes nothing outside the heap

// cold_off_block answers a block of `bytes` bytes outside the collected heap,
// zeroed when `zero`; `off` notes it
fn cold_off_block(bytes usize, zero bool, mut off []voidptr) voidptr {
	mut p := unsafe { nil }
	if zero {
		p = unsafe { C.calloc(1, bytes) }
	} else {
		p = unsafe { C.malloc(bytes) }
	}
	if p == unsafe { nil } {
		panic('refs merge: no memory for a list of ${bytes} bytes')
	}
	off << p
	return p
}

// cold_off_ints answers a list of `len` ints with room for `n` on a block
// outside the collected heap (zeroed when `zero`); the three after it are the
// same for offsets, hashes and flags
fn cold_off_ints(n int, len int, zero bool, mut off []voidptr) []int {
	mut l := []int{}
	unsafe {
		l.data = cold_off_block(usize(n) * sizeof(int), zero, mut off)
		l.cap = n
		l.len = len
		l.flags = .nofree
	}
	return l
}

fn cold_off_i64s(n int, len int, mut off []voidptr) []i64 {
	mut l := []i64{}
	unsafe {
		l.data = cold_off_block(usize(n) * sizeof(i64), false, mut off)
		l.cap = n
		l.len = len
		l.flags = .nofree
	}
	return l
}

fn cold_off_u64s(n int, mut off []voidptr) []u64 {
	mut l := []u64{}
	unsafe {
		l.data = cold_off_block(usize(n) * sizeof(u64), false, mut off)
		l.cap = n
		l.flags = .nofree
	}
	return l
}

fn cold_off_bools(n int, mut off []voidptr) []bool {
	mut l := []bool{}
	unsafe {
		l.data = cold_off_block(usize(n) * sizeof(bool), false, mut off)
		l.cap = n
		l.flags = .nofree
	}
	return l
}

// lin_off_i64s / lin_off_u64s — a lineage merge's offset or hash list with
// room for `n` (its exact count): outside the collected heap when that is
// cold_scratch_off_min bytes or more, `off` noting the block; the merge's
// caller frees them (cold_off_free). A top segment's merge made three such
// lists of about 24 bytes a record in the collected heap, alive for the
// whole merge: the live set a collection then marked, and its goal with it
// (cx-platform-store#99 slice 6c)
fn lin_off_i64s(n int, mut off []voidptr) []i64 {
	if i64(n) * 8 >= cold_scratch_off_min {
		return cold_off_i64s(n, 0, mut off)
	}
	return []i64{cap: n}
}

fn lin_off_u64s(n int, mut off []voidptr) []u64 {
	if i64(n) * 8 >= cold_scratch_off_min {
		return cold_off_u64s(n, mut off)
	}
	return []u64{cap: n}
}

// cold_off_free frees the blocks `off` notes and empties it
fn cold_off_free(mut off []voidptr) {
	for p in off {
		unsafe { C.free(p) }
	}
	unsafe { off.grow_len(-off.len) }
}

@[inline]
fn cold_is_off(data voidptr, off []voidptr) bool {
	for p in off {
		if p == data {
			return true
		}
	}
	return false
}

// cold_merge_scratch_end frees the blocks a merge took outside the collected
// heap and empties every list that stood on one (a list that outgrew its
// block moved to the collected heap and is left as it is)
fn cold_merge_scratch_end(mut scr ColdMergeScratch) {
	if scr.off.len == 0 {
		return
	}
	cold_plan_end(mut scr.dplan, scr.off)
	cold_plan_end(mut scr.aplan, scr.off)
	cold_join_out_end(mut scr.dout, scr.off)
	cold_join_out_end(mut scr.aout, scr.off)
	for mut m in scr.douts {
		cold_rec_map_end(mut m, scr.off)
	}
	for mut m in scr.aouts {
		cold_rec_map_end(mut m, scr.off)
	}
	if cold_is_off(scr.eq.data, scr.off) {
		scr.eq = []int{}
	}
	for p in scr.off {
		unsafe { C.free(p) }
	}
	unsafe { scr.off.grow_len(-scr.off.len) }
}

fn cold_plan_end(mut p ColdGroupPlan, off []voidptr) {
	for mut m in p.anc {
		cold_rec_map_end(mut m, off)
	}
	if cold_is_off(p.klvl.data, off) {
		p.klvl = []int{}
	}
	if cold_is_off(p.krec.data, off) {
		p.krec = []int{}
	}
}

fn cold_rec_map_end(mut m ColdRecMap, off []voidptr) {
	if cold_is_off(m.keys.data, off) || cold_is_off(m.vals.data, off) {
		m.keys = []int{}
		m.vals = []i64{}
		m.mask = 0
		m.n = 0
	}
}

fn cold_join_out_end(mut o ColdJoinOut, off []voidptr) {
	if cold_is_off(o.off.data, off) || cold_is_off(o.new.data, off) || cold_is_off(o.fh.data, off) {
		o.off = []i64{}
		o.new = []bool{}
		o.fh = []u64{}
	}
}

// cold_rec_map_in makes `m` an empty record map for `n` records, in its own
// room when that is big enough (cold_rec_map's size: the next power of two
// at or above 2n+2, 16 at least); a big one stands outside the collected heap
fn cold_rec_map_in(mut m ColdRecMap, n int, mut off []voidptr, om i64) {
	mut c := 16
	for c < 2 * n + 2 {
		c <<= 1
	}
	if i64(c) * 12 >= om {
		m.keys = cold_off_ints(c, c, true, mut off)
		m.vals = cold_off_i64s(c, c, mut off)
		m.mask = c - 1
		m.n = 0
		return
	}
	if m.keys.cap < c || m.vals.cap < c {
		m = cold_rec_map(n)
		return
	}
	unsafe {
		m.keys.grow_len(c - m.keys.len)
		m.vals.grow_len(c - m.vals.len)
		vmemset(m.keys.data, 0, c * int(sizeof(int)))
	}
	m.mask = c - 1
	m.n = 0
}

// cold_rec_maps_in makes `ms` `k` empty record maps for the counts `ns`
fn cold_rec_maps_in(mut ms []ColdRecMap, ns []int, mut off []voidptr, om i64) {
	for ms.len < ns.len {
		ms << ColdRecMap{}
	}
	unsafe { ms.grow_len(ns.len - ms.len) }
	for i, n in ns {
		cold_rec_map_in(mut ms[i], n, mut off, om)
	}
}

// cold_join_out_in empties `o` and gives it room for `n` records
fn cold_join_out_in(mut o ColdJoinOut, n int, mut off []voidptr, om i64) {
	if i64(n) * 2 * 8 >= om {
		o.off = cold_off_i64s(n, 0, mut off)
		o.new = cold_off_bools(n, mut off)
		o.fh = cold_off_u64s(n, mut off)
		return
	}
	if o.off.cap < n {
		o.off = []i64{cap: 2 * n}
		o.new = []bool{cap: 2 * n}
		o.fh = []u64{cap: 2 * n}
		return
	}
	unsafe {
		o.off.grow_len(-o.off.len)
		o.new.grow_len(-o.new.len)
		o.fh.grow_len(-o.fh.len)
	}
}

// cold_ints_in empties `l` with room for `n`
fn cold_ints_in(mut l []int, n int, mut off []voidptr, om i64) {
	if i64(n) * 2 * 4 >= om {
		l = cold_off_ints(n, 0, false, mut off)
		return
	}
	if l.cap < n {
		l = []int{cap: 2 * n}
		return
	}
	unsafe { l.grow_len(-l.len) }
}
