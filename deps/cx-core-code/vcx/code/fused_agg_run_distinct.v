@[has_globals]
module code

import cx
import os
import sync.stdatomic

// fused_agg_run_distinct.v — cx-core-code#309 (cx pivots TPC-H q21's $lates and $supps, cx build
// --native): a grouping by an int key in order (the run pass, FaPlan.runs) whose int column with
// no null cell is read by [$count [$distinct $group/X]] alone is not laid out per group: a group
// of a key in order is one range of rows of the list (its first row and its count), so each
// group's distinct values are read straight from the column's chunks, on the workers, a range of
// groups a worker (fa_run_dis_range). The layout was a copy of the column in its own order
// (fa_place) folded after (fa_fold_range): at SF1 on box-p (cell box-p-cea28, core b5fa5153,
// 1 ms samples) 24 + 26 of the workers' ms beside fa_scan's 58. Both tiers read this one pass.

// g_fa_run_distinct counts the run groupings whose distinct counts were read from the column
// (fused_run_distinct_test.v). fa_run_dis_env_off (CX_FUSED_RUN_DISTINCT=0) and g_fa_run_dis_off
// (a test's): laid out and folded, as before (a measurement reads both).
__global g_fa_run_distinct = u64(0)
__global g_fa_run_dis_off = false

const fa_run_dis_env_off = os.getenv('CX_FUSED_RUN_DISTINCT') == '0'

// g_fa_run_sums counts the run ranges whose float sums were folded from the column's rows
// (fused_run_sum_test.v). fa_run_sum_env_off (CX_FUSED_RUN_SUM=0) and g_fa_run_sum_off (a
// test's): laid out and folded, as before (cx-core-code#309, TPC-H q18's $big; a measurement
// reads both).
__global g_fa_run_sums = u64(0)
__global g_fa_run_sum_off = false

const fa_run_sum_env_off = os.getenv('CX_FUSED_RUN_SUM') == '0'

// fa_run_dis_plan marks the read columns whose distinct counts a run pass reads from the column
// (FaPlan.rdis) and takes them out of the layout; it answers whether it marked any. A column
// qualifies when it is an int column with no null cell, laid out, and every output that reads it
// is a distinct count.
//
// cx-core-code#309: a float column with no null cell whose every reader is a [$sum] qualifies too
// (its sums folded from the column's rows, a group's range in row order: the walker's left fold
// from 0.0, as fa_fold's over the layout).
fn fa_run_dis_plan(mut fp FaPlan) bool {
	nc := fp.cols.len
	fp.rdis = []bool{len: nc}
	dis_on := !fa_run_dis_env_off && !g_fa_run_dis_off
	sum_on := !fa_run_sum_env_off && !g_fa_run_sum_off
	if (!dis_on && !sum_on) || !fp.runs {
		return false
	}
	mut any := false
	for ci in 0 .. nc {
		if !fp.lay[ci] || fp.nul[ci] || fp.isum[ci] {
			continue
		}
		flt := fp.flt[ci]
		if (flt && !sum_on) || (!flt && !dis_on) {
			continue
		}
		want := if flt { FaOp.sum } else { FaOp.ndistinct }
		mut ok := false
		for o in fp.outs {
			if o.op == .corr && o.col2 == ci {
				ok = false
				break
			}
			if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] || o.col != ci {
				continue
			}
			if o.op != want {
				ok = false
				break
			}
			ok = true
		}
		if ok {
			fp.rdis[ci] = true
			fp.lay[ci] = false
			any = true
		}
	}
	return any
}

// fa_run_dis_undo lays the marked columns out again (a run pass that bailed leaves the grouping to
// the passes after it, which read the layout).
fn fa_run_dis_undo(mut fp FaPlan) {
	for ci in 0 .. fp.rdis.len {
		if fp.rdis[ci] {
			fp.lay[ci] = true
		}
	}
	fp.rdis = []bool{len: fp.cols.len}
}

// fa_run_dis_done answers, per output, whether fa_run_dis_range answers it (the folds skip it).
fn fa_run_dis_done(fp &FaPlan) []bool {
	mut done := []bool{len: fp.outs.len}
	for oi, o in fp.outs {
		if o.op in [.ndistinct, .sum] && o.col < fp.rdis.len && fp.rdis[o.col] {
			done[oi] = true
		}
	}
	return done
}

// fa_row_chunk answers the chunk of `l` that holds row `r` (l.starts: each chunk's first row).
fn fa_row_chunk(l &cx.ShapedRecordList, r int) int {
	mut lo := 0
	mut hi := l.chunks.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if l.starts[mid] <= r {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

// fa_run_dis_range answers the distinct counts `done` marks for merged groups [glo, ghi) of a key
// in order: group gi is rows [g.first[gi], g.first[gi] + g.counts[gi]) of `l`; its values are
// copied from the column's chunks into a buffer and counted as fa_fold_range counts a layout's
// group — a few compared pairwise, more sorted and counted by runs.
@[direct_array_access]
fn fa_run_dis_range(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, g &FaGroups, glo int, ghi int, answers []&FaAnswer, done []bool) {
	if glo >= ghi {
		return
	}
	mut buf := []i64{len: 64}
	seg := !fa_raw_key_off && !g_fa_raw_key_off
	mut nseg := 0
	mut nsums := 0
	defer {
		if nseg > 0 {
			stdatomic.add_u64(&g_fa_dis_seg, nseg)
		}
		if nsums > 0 {
			stdatomic.add_u64(&g_fa_run_sums, nsums)
		}
	}
	for oi, o in fp.outs {
		if !done[oi] {
			continue
		}
		mut a := answers[oi]
		field := p.exprs[fp.cols[o.col]].field
		if o.op == .sum {
			fa_run_sum_groups(l, field, g, glo, ghi, mut a)
			nsums++
			continue
		}
		mut chi := fa_row_chunk(l, g.first[glo])
		mut c := l.chunks[chi].col(field)
		mut base := l.starts[chi]
		mut end := base + l.chunks[chi].rows
		mut kw := c.width()
		mut kp := c.values_ptr()
		mut direct := kw in [1, 2, 4, 8] && !isnil(kp)
		for gi in glo .. ghi {
			r0 := g.first[gi]
			n := g.counts[gi]
			if n > buf.len {
				buf = []i64{len: n + n / 2}
			}
			if seg {
				// cx-core-code#309: a chunk segment at a time, at the column's width
				mut x := 0
				for x < n {
					r := r0 + x
					for r >= end {
						chi++
						c = l.chunks[chi].col(field)
						base = l.starts[chi]
						end = base + l.chunks[chi].rows
						kw = c.width()
						kp = c.values_ptr()
						direct = kw in [1, 2, 4, 8] && !isnil(kp)
					}
					m := if n - x < end - r { n - x } else { end - r }
					off := r - base
					if direct && kw == 8 {
						pv := unsafe { &i64(kp) }
						for y in 0 .. m {
							buf[x + y] = unsafe { pv[off + y] }
						}
					} else if direct && kw == 4 {
						pv := unsafe { &i32(kp) }
						for y in 0 .. m {
							buf[x + y] = i64(unsafe { pv[off + y] })
						}
					} else {
						for y in 0 .. m {
							buf[x + y] = if direct {
								fa_int_cell(kp, kw, off + y)
							} else {
								c.int_value(off + y)
							}
						}
					}
					x += m
				}
				nseg++
			} else {
				for x in 0 .. n {
					r := r0 + x
					for r >= end {
						chi++
						c = l.chunks[chi].col(field)
						base = l.starts[chi]
						end = base + l.chunks[chi].rows
						kw = c.width()
						kp = c.values_ptr()
						direct = kw in [1, 2, 4, 8] && !isnil(kp)
					}
					buf[x] = if direct { fa_int_cell(kp, kw, r - base) } else { c.int_value(r - base) }
				}
			}
			mut k := 0
			if n <= 16 {
				for x in 0 .. n {
					v := buf[x]
					mut seen := false
					for y in 0 .. x {
						if buf[y] == v {
							seen = true
							break
						}
					}
					if !seen {
						k++
					}
				}
			} else {
				mut s := buf[..n]
				s.sort()
				k = 1
				for x in 1 .. n {
					if s[x] != s[x - 1] {
						k++
					}
				}
			}
			a.ints[gi] = k
		}
	}
}

// fa_run_sum_groups folds float field `field`'s sum of merged groups [glo, ghi) of a key in order
// into `a`: group gi is rows [g.first[gi], g.first[gi] + g.counts[gi]) of `l`, folded from 0.0 in
// row order a chunk segment at a time — the column's f64 lane where it is one, else
// cx.Column.float_value (cx-core-code#309: fa_fold's left fold over the layout, with no layout).
@[direct_array_access]
fn fa_run_sum_groups(l &cx.ShapedRecordList, field int, g &FaGroups, glo int, ghi int, mut a FaAnswer) {
	mut chi := fa_row_chunk(l, g.first[glo])
	mut c := l.chunks[chi].col(field)
	mut base := l.starts[chi]
	mut end := base + l.chunks[chi].rows
	mut pv := unsafe { &f64(c.values_ptr()) }
	mut direct := c.kind() == .float64 && c.all_valid() && !isnil(pv)
	for gi in glo .. ghi {
		r0 := g.first[gi]
		n := g.counts[gi]
		// RULING SUM-270 (a): fixed blocks of 65,536 of the group's rows, each from 0.0 (bs), their
		// sums added in order (s) — sum_blocks.v
		mut s := 0.0
		mut bs := 0.0
		mut x := 0
		for x < n {
			r := r0 + x
			for r >= end {
				chi++
				c = l.chunks[chi].col(field)
				base = l.starts[chi]
				end = base + l.chunks[chi].rows
				pv = unsafe { &f64(c.values_ptr()) }
				direct = c.kind() == .float64 && c.all_valid() && !isnil(pv)
			}
			m0 := if n - x < end - r { n - x } else { end - r }
			left := sum_block_rows - x % sum_block_rows
			m := if m0 < left { m0 } else { left }
			off := r - base
			if direct {
				for y in 0 .. m {
					bs += unsafe { pv[off + y] }
				}
			} else {
				for y in 0 .. m {
					bs += c.float_value(off + y)
				}
			}
			x += m
			if x % sum_block_rows == 0 {
				s += bs
				bs = 0.0
			}
		}
		a.flts[gi] = s + bs
	}
}
