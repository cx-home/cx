@[has_globals]
module code

import os

// fused_lane_arena.v — cx-core-code#309: a grouped pass's worker (fl_scan) takes its float steps'
// lanes from blocks of its own. A summed or kept binding that is float arithmetic,
//
//   [= $dp [* $l.l_extendedprice [- 1 $l.l_discount]]]  …  [$sum $group/dp]
//
// is written a chunk into a lane of the chunk's rows (fl_arith_flt: one array a binding, each
// later step written over it), and the range keeps a summed-only column's lanes until its fold
// (fl_lane_fold). Each lane was a fresh array — 512 KB of f64 at 65,536 rows, from the heap's large
// spans: taken under the heap's one lock by every worker and zero-filled (TPC-H at SF1 on box-p,
// cell box-p-cea28: 31 of q01's 16 scan workers' 111 ms waiting for that lock under the step's
// array and 18 zero-filling it; q07's 12 of 75).
//
// FlArena is ONE worker's blocks for ONE chunk range. A lane is a slice of the block at hand: the
// step that takes it writes every one of its rows before anything reads them (fl_flt_step,
// fl_fma_step), nothing appends to it, and the slice keeps its block alive for whoever keeps the
// lane. The first chunk's lanes are an array each, as before; at each later chunk the worker knows
// the most f64s a chunk took a row, and the first lane that finds no room takes one block for the
// rest of the range at that rate (a chunk's rows over, at most fl_arena_max f64s) — one array a
// range where there was one a chunk and a lane.

// g_fl_arena_lanes counts the lanes taken from a block that held another lane already or holds
// room for more (fused_lane_arena_test.v). fl_arena_env_off (CX_FUSED_LANE_ARENA=0) and
// g_fl_arena_off (a test's): an array a lane, as before (a measurement reads both).
__global g_fl_arena_lanes = u64(0)
__global g_fl_arena_off = false

const fl_arena_env_off = os.getenv('CX_FUSED_LANE_ARENA') == '0'

// fl_arena_max — the most f64s of one block (32 MB)
const fl_arena_max = 4 << 20

@[heap]
struct FlArena {
mut:
	blk      []f64 // the block at hand
	at       int   // its f64s taken
	took     i64   // f64s taken since the chunk at hand began
	rows     int   // the chunk at hand's rows
	max_took i64   // the chunk that took the most a row: its f64s
	max_rows int   // and its rows
	want     int   // the f64s a new block holds (0: a lane's own)
}

// fl_arena_of answers a new arena for a worker's range, or nil with the switch off.
fn fl_arena_of() voidptr {
	if fl_arena_env_off || g_fl_arena_off {
		return unsafe { nil }
	}
	return voidptr(&FlArena{})
}

// fl_arena_chunk starts a chunk of `rows` rows on arena `ar` (nil: nothing); `left` is the rows of
// the range from this chunk on.
fn fl_arena_chunk(ar voidptr, rows int, left int) {
	if isnil(ar) {
		return
	}
	mut a := unsafe { &FlArena(ar) }
	// the chunk before: the most f64s a row so far (took / rows compared as products)
	if a.rows > 0 && a.took > 0 && (a.max_rows == 0 || a.took * i64(a.max_rows) > a.max_took * i64(a.rows)) {
		a.max_took = a.took
		a.max_rows = a.rows
	}
	a.took = 0
	a.rows = rows
	a.want = 0
	if a.max_rows > 0 && left > 0 {
		mut w := a.max_took * i64(left) / i64(a.max_rows) + i64(rows)
		if w > i64(fl_arena_max) {
			w = i64(fl_arena_max)
		}
		a.want = int(w)
	}
}

// fl_arena_f64 answers a lane of `rows` f64s whose every row the caller writes before any is read:
// the next `rows` of arena `ar`'s block, a new block when it has no room; an array of its own when
// `ar` is nil, in the range's first chunk, or for a lane no block would hold.
fn fl_arena_f64(ar voidptr, rows int) []f64 {
	if isnil(ar) || rows <= 0 {
		// (piece P19 stmt-scratch-tmp: a comparison operand's lane is the arena's, fused_stmt_tmp.v)
		// (piece P23, slice G: a computed binding's lane too — sg_calc_on)
		if rows > 0 && (st_cmp_on() || sg_calc_on()) {
			return st_tmp[f64](rows)
		}
		return []f64{len: rows}
	}
	mut a := unsafe { &FlArena(ar) }
	a.took += i64(rows)
	if a.at + rows > a.blk.len {
		if a.want < 2 * rows {
			if st_cmp_on() || sg_calc_on() {
				return st_tmp[f64](rows)
			}
			return []f64{len: rows}
		}
		a.blk = fa_unfilled[f64](a.want)
		a.at = 0
	}
	lo := a.at
	a.at += rows
	g_fl_arena_lanes++
	return a.blk[lo..lo + rows]
}
