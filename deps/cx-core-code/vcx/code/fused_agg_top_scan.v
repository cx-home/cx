@[has_globals]
module code

import cx
import math
import os

// fused_agg_top_scan.v — https://github.com/cx-home/cx-core-code/issues/339 piece P6 fa-top-scan
// (LEVERS T1, H2O g8 at one core). A chunk-range group-by on ONE worker (one part: its local
// groups are the groups) whose read column has no null cell and is read only by top-N outputs
// ([?for-array [in $v $group/X] [order-by $v desc] [take N] [yield $v]]) keeps each group's first N
// in the order as the scan visits its rows: fa_fold's .top stable insertion into the kept run, per
// row in row order — the run the fold would build from the layout, which holds the group's cells in
// that same row order. The column is not laid out (no row-to-group array, no fa_place) and the fold
// does not walk it; the answers take each group's run (fa_top_scan_answers). A NaN or a signed zero
// (whose place is the walker's sort's) bails the pass, as the fold's insertion does, and the
// grouped pass answers. On more than one worker, on the segment and run routes, and for a column
// another aggregate also reads, the layout answers as before.
//
// g_fa_topscan_runs counts the groupings whose top-Ns the scan kept (fused_agg_top_scan_test.v);
// fa_topscan_env_off (CX_FA_TOPSCAN=0) and g_fa_topscan_off (a test's): the layout and the fold, as
// before.
__global g_fa_topscan_runs = u64(0)
__global g_fa_topscan_off = false

const fa_topscan_env_off = os.getenv('CX_FA_TOPSCAN') == '0'

// fa_topscan_take_max — a top-N of a larger N keeps the layout: the runs hold N cells a group
// beside the answer's own N a group, where the layout holds one cell a row
const fa_topscan_take_max = 64

// FaTopRun is one top-N output's kept runs by local group, written by the scan.
struct FaTopRun {
mut:
	oi   int // the output (index into FaPlan.outs)
	ci   int // its read column
	take int
	desc bool
	flt  bool
	n    []int // per local group: its kept values' count (at most take)
	vf   []f64 // per local group lg: its kept values at lg * take .. (a float column)
	vi   []i64 // (an int column)
}

// fa_top_scan_plan marks plan `fp`'s read columns whose top-Ns the one-worker scan keeps (fp.tops)
// and takes them out of the layout; false (the plan as it was) when there is none. Its caller
// calls it on one worker only, after the segment route's choice.
fn fa_top_scan_plan(mut fp FaPlan) bool {
	if fa_topscan_env_off || g_fa_topscan_off || fp.runs || fp.seg {
		return false
	}
	mut tops := []bool{len: fp.cols.len}
	mut any := false
	for ci in 0 .. fp.cols.len {
		if !fp.lay[ci] || fp.nul[ci] || fp.isum[ci] {
			continue
		}
		mut n := 0
		mut other := false
		for o in fp.outs {
			if o.op == .corr && o.col2 == ci {
				other = true
			}
			if o.op in [.key, .nth, .kcast, .count, .arith, .alias, .post] || o.col != ci {
				continue
			}
			if o.op == .top && o.take <= fa_topscan_take_max {
				n++
			} else {
				other = true
			}
		}
		if n > 0 && !other {
			tops[ci] = true
			any = true
		}
	}
	if !any {
		return false
	}
	for ci in 0 .. fp.cols.len {
		if tops[ci] {
			fp.lay[ci] = false
		}
	}
	fp.tops = tops
	return true
}

// fa_top_scan_new answers the scan's runs for plan `fp`'s top-N outputs whose column fp.tops marks
// (empty: fa_top_scan_chunk grows them as the groups open).
fn fa_top_scan_new(fp &FaPlan) []FaTopRun {
	mut rs := []FaTopRun{}
	for oi, o in fp.outs {
		if o.op != .top || !fp.tops[o.col] {
			continue
		}
		rs << FaTopRun{
			oi:   oi
			ci:   o.col
			take: o.take
			desc: o.desc
			flt:  fp.flt[o.col]
		}
	}
	return rs
}

// fa_top_scan_chunk adds chunk `ch`'s `rows` rows (row i's local group at pg[i]; `ng` local groups
// open) to each run of `rs`, in row order; false when a float cell is a NaN or a signed zero (the
// pass bails).
fn fa_top_scan_chunk(ch &cx.Chunk, p &FlPlan, fp &FaPlan, mut rs []FaTopRun, rows int, pg &int, ng int) bool {
	for mut r in rs {
		t := r.take
		if r.n.len < ng {
			// a run per local group opened so far (grown by half again, so a group a chunk is no
			// copy a chunk)
			want := if ng > r.n.len + r.n.len / 2 { ng } else { r.n.len + r.n.len / 2 }
			add := want - r.n.len
			r.n << []int{len: add}
			if r.flt {
				r.vf << []f64{len: add * t}
			} else {
				r.vi << []i64{len: add * t}
			}
		}
		if rows == 0 {
			continue
		}
		c := ch.col(p.exprs[fp.cols[r.ci]].field)
		pn := unsafe { &int(r.n.data) }
		if r.flt {
			src := unsafe { &f64(c.values_ptr()) }
			if isnil(src) {
				return false
			}
			pv := unsafe { &f64(r.vf.data) }
			for i in 0 .. rows {
				v := unsafe { src[i] }
				if math.is_nan(v) || (v == 0.0 && math.signbit(v)) {
					return false
				}
				lg := unsafe { pg[i] }
				base := lg * t
				m := unsafe { pn[lg] }
				mut at := m
				if r.desc {
					for at > 0 && v > unsafe { pv[base + at - 1] } {
						at--
					}
				} else {
					for at > 0 && v < unsafe { pv[base + at - 1] } {
						at--
					}
				}
				if at >= t {
					continue
				}
				mut q := if m < t { m } else { t - 1 }
				for q > at {
					unsafe {
						pv[base + q] = pv[base + q - 1]
					}
					q--
				}
				unsafe {
					pv[base + at] = v
				}
				if m < t {
					unsafe {
						pn[lg] = m + 1
					}
				}
			}
		} else {
			pv := unsafe { &i64(r.vi.data) }
			for i in 0 .. rows {
				v := c.int_value(i)
				lg := unsafe { pg[i] }
				base := lg * t
				m := unsafe { pn[lg] }
				mut at := m
				if r.desc {
					for at > 0 && v > unsafe { pv[base + at - 1] } {
						at--
					}
				} else {
					for at > 0 && v < unsafe { pv[base + at - 1] } {
						at--
					}
				}
				if at >= t {
					continue
				}
				mut q := if m < t { m } else { t - 1 }
				for q > at {
					unsafe {
						pv[base + q] = pv[base + q - 1]
					}
					q--
				}
				unsafe {
					pv[base + at] = v
				}
				if m < t {
					unsafe {
						pn[lg] = m + 1
					}
				}
			}
		}
	}
	return true
}

// fa_top_scan_answers writes the one part `pt`'s runs into their outputs' answers (merged group
// g.gmaps[0][lg] takes local group lg's run) and answers `done0` (or a new one) with those outputs
// marked done, so the fold skips them.
fn fa_top_scan_answers(fp &FaPlan, g &FaGroups, pt &FaPart, answers []&FaAnswer, done0 []bool) []bool {
	mut done := if done0.len > 0 { done0.clone() } else { []bool{len: fp.outs.len} }
	gm := g.gmaps[0]
	for r in pt.topr {
		mut a := answers[r.oi]
		t := r.take
		for lg in 0 .. gm.len {
			gi := gm[lg]
			m := if lg < r.n.len { r.n[lg] } else { 0 }
			a.lens[gi] = m
			if r.flt {
				for x in 0 .. m {
					a.flts[gi * t + x] = r.vf[lg * t + x]
				}
			} else {
				for x in 0 .. m {
					a.ints[gi * t + x] = r.vi[lg * t + x]
				}
			}
		}
		done[r.oi] = true
	}
	g_fa_topscan_runs++
	return done
}
