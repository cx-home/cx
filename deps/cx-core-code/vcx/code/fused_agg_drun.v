@[has_globals]
module code

import os
import math
import cx

// fused_agg_drun.v — https://github.com/cx-home/cx-core-code/issues/270 (H2O g1q5: sum v1 v2 v3 by id6, 1e5
// groups in 1e7 rows, cx build --native): a packed key of many groups whose codes are few enough for
// an array (at most 2^fa_drun_bits, the workers' arrays no longer than the rows) folds by the code
// itself, not by a hash partition's table.
//
// The run route (fa_intern_runs + fa_irun_fold) lists every row by hash partition with its entry,
// hash, code and every read cell — 40 bytes a row for g1q5 — and each partition's walk probes a
// table a row (x86 profile of g1q5, box-d3 x86-pc270gp2: fa_irun_list 771 + fa_irun_fold 559 of
// the workers' samples, the list ~55 % and the fold ~37 % of the query's wall). Here each worker walks
// its chunk range once and keeps, by code, the rows it saw, the first of them and each int column's
// sum (an int sum is the same in any order: every cell within ±fa_drun_abs, so no prefix in any
// order passes ±2^53); a float column is listed by code range (the code and the cell: 12 bytes a row
// for g1q5), each range's walk folding its groups' floats in row order — the same left fold (a mean)
// and the same SUM-270 blocks (a [$sum], FBlockSums) the layout's fold makes. A range's groups are
// its codes that some worker saw, in first-row order (fa_part_bits reads a partition's first rows
// ascending); their ranks come from their first rows (fa_part_merge), so the answer is the run
// route's bytes.
//
// Taken only when every output is the key, the count, a [$sum] / [$math:mean] (no :skip) of a
// float column or of an int column only summed or averaged, or a float column's first N in an order
// (a top-N, folded over the range's layout), no read column has null cells, and the
// codes are at most 2^fa_drun_bits and the rows over the workers; an int cell past ±fa_drun_abs
// leaves it for the run route.

__global (
	// g_fa_drun_runs: the groupings folded by code (a test reads it); g_fa_drun_bails: those left
	// for the run route by an int cell past ±fa_drun_abs
	g_fa_drun_runs  u64
	g_fa_drun_bails u64
	// g_fa_drun_off (a test's) and fa_drun_env_off (CX_FUSED_DENSE_RUNS=0): the run route, as before
	g_fa_drun_off   bool
	// https://github.com/cx-home/cx-core-code/issues/270 G8-A (H2O g1q8, top 2 v3 by id6): g_fa_drun_tops counts the
	// top-N outputs folded in the workers' walk by code (no listing, no layout); g_fa_drun_top_off
	// (a test's) and fa_drun_top_env_off (CX_DRUN_TOP_WALK=0): listed by code range and laid out, as before
	g_fa_drun_tops    u64
	g_fa_drun_top_off bool
)

const fa_drun_env_off = os.getenv('CX_FUSED_DENSE_RUNS') == '0'

const fa_drun_top_env_off = os.getenv('CX_DRUN_TOP_WALK') == '0'

// fa_drun_top_most — the largest N a walk keeps by code (a worker's kept values: 8 * N bytes a code)
const fa_drun_top_most = 16

// fa_drun_bits — the most code bits (2^20 codes: a worker's arrays 8 bytes a code and 8 an int column)
const fa_drun_bits = 20

// fa_drun_abs — the largest int cell a worker sums out of row order: with fewer than 2^31 rows no
// prefix of any order passes ±2^52, under fa_exact_max, so neither a checked add nor a mean's bound fails
const fa_drun_abs = i64(1) << 21

// fa_drun_ok reports whether a packed key's plan folds by code.
fn fa_drun_ok(fp &FaPlan) bool {
	if fa_drun_env_off || g_fa_drun_off || !fp.pack || fp.pbits > fa_drun_bits || fp.pbits < 1
		|| fp.having.len != 0 {
		return false
	}
	for ci in 0 .. fp.cols.len {
		if fp.nul[ci] {
			return false
		}
	}
	// an int column is read only by sums, means, maxima and minima (every other output on it
	// returns below), all folded in the workers' walk: no layout is read
	for o in fp.outs {
		if o.op in [.key, .nth, .kcast, .count, .alias] {
			continue
		}
		// a float column's first `take` in an order (H2O g1q8) folds over its range's layout
		if o.op == .top && fp.flt[o.col] {
			continue
		}
		// https://github.com/cx-home/cx-core-code/issues/270 (design slice 2, H2O g1q7): an int column's [$max] / [$min]
		// (order-free, exact) and an arith of two outputs (fa_fold_range's, over their answers)
		if (o.op in [.max, .min] && !fp.flt[o.col]) || o.op == .arith {
			continue
		}
		if o.op !in [.sum, .mean] || o.skip {
			return false
		}
	}
	return true
}

// FaDrunW is one worker's walk of its chunk range: by code, the rows seen (cnt), the first of them
// plus one (fst; 0: none), each int column's sum (isum, code * ni + k) and, when an output reads
// them, its greatest and least cell (imax, imin, code * ni + k); the rows per code range (pcnt).
struct FaDrunW {
mut:
	cnt  []u32
	fst  []u32
	isum []i64
	imax []i64
	imin []i64
	pcnt []int
	bad  bool
	// a selection's walk (fused_sel_agg.v): the kept rows' numbers in their chunks, chunk after
	// chunk, and each chunk's count; sel_bail: a column the selection's kernels do not read
	kr       []u16
	kn       []int
	sel_bail bool
	// G8-A: each walk-folded top-N's kept values by code (tk[k]: code * N + j, C heap, outside the
	// collected heap) and how many a code keeps (tn[k]: one byte a code); top_bail: a NaN or a
	// signed zero met (the walker's sort places it: the run route answers, and it bails too)
	tk       []&f64
	tn       []&u8
	top_bail bool
}

// FaDrunTop is a top-N output the workers' walk folds by code: its output, read column, N and order.
struct FaDrunTop {
	oi   int
	ci   int
	t    int
	desc bool
}

// fa_drun_tops answers the top-N outputs the walk folds by code (https://github.com/cx-home/cx-core-code/issues/270
// G8-A): a float column read by no output but top-Ns of at most fa_drun_top_most values. The first N
// of a group's floats in an order is the same in any row order — equal floats are the same value,
// and a NaN or a signed zero bails — so each worker keeps a code's N best of its rows and the fold
// merges the workers' kept values: no row listed by code range, no layout by group.
fn fa_drun_tops(fp &FaPlan) []FaDrunTop {
	mut r := []FaDrunTop{}
	if fa_drun_top_env_off || g_fa_drun_top_off {
		return r
	}
	for oi, o in fp.outs {
		if o.op != .top || !fp.flt[o.col] || o.take < 1 || o.take > fa_drun_top_most {
			continue
		}
		mut only := true
		for o2 in fp.outs {
			if o2.op in [.key, .nth, .kcast, .count, .alias, .arith] {
				continue
			}
			if (o2.col == o.col || (o2.op == .corr && o2.col2 == o.col))
				&& (o2.op != .top || o2.take < 1 || o2.take > fa_drun_top_most) {
				only = false
			}
		}
		if only {
			r << FaDrunTop{
				oi:   oi
				ci:   o.col
				t:    o.take
				desc: o.desc
			}
		}
	}
	return r
}

// fa_drun_free releases the workers' kept top-N values (C heap).
fn fa_drun_free(ws []FaDrunW) {
	for x in ws {
		for q in x.tk {
			if !isnil(q) {
				unsafe { C.free(q) }
			}
		}
		for q in x.tn {
			if !isnil(q) {
				unsafe { C.free(q) }
			}
		}
	}
}

// FaDrunI is what the walk folds of each int column (index k of icols): its sum (and the bound
// that keeps any order's prefix exact), its greatest cell, its least.
struct FaDrunI {
	sum []bool
	max []bool
	min []bool
	anx bool // some column's max
	ann bool // some column's min
}

// fa_drun_ints reads, for each int column, which folds an output takes of it.
fn fa_drun_ints(fp &FaPlan, icols []int) FaDrunI {
	ni := icols.len
	mut su := []bool{len: ni}
	mut mx := []bool{len: ni}
	mut mn := []bool{len: ni}
	for o in fp.outs {
		if o.op !in [.sum, .mean, .max, .min] || fp.flt[o.col] {
			continue
		}
		k := icols.index(o.col)
		match o.op {
			.max { mx[k] = true }
			.min { mn[k] = true }
			else { su[k] = true }
		}
	}
	return FaDrunI{
		sum: su
		max: mx
		min: mn
		anx: mx.any(it)
		ann: mn.any(it)
	}
}

// fa_drun_walk walks chunks [c_lo, c_hi): each row's code, counted, its first row kept, its int
// columns (icols) summed by code.
fn fa_drun_walk(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, icols []int, fi &FaDrunI, tops []FaDrunTop, c_lo int, c_hi int, np int, sh u32) FaDrunW {
	span := 1 << u32(fp.pbits)
	ni := icols.len
	mut r := FaDrunW{
		cnt:  []u32{len: span}
		fst:  []u32{len: span}
		isum: []i64{len: span * ni}
		pcnt: []int{len: np}
	}
	for tp in tops {
		r.tk << unsafe { &f64(C.malloc(usize(span) * usize(tp.t) * 8)) }
		r.tn << unsafe { &u8(C.calloc(usize(span), 1)) }
	}
	if fi.anx {
		r.imax = []i64{len: span * ni, init: min_i64}
	}
	if fi.ann {
		r.imin = []i64{len: span * ni, init: max_i64}
	}
	pmx := unsafe { &i64(r.imax.data) }
	pmn := unsafe { &i64(r.imin.data) }
	mut codes := fa_unfilled[i64](cx.chunk_rows_max)
	pcode := unsafe { &i64(codes.data) }
	pcn := unsafe { &u32(r.cnt.data) }
	pfs := unsafe { &u32(r.fst.data) }
	pis := unsafe { &i64(r.isum.data) }
	ppc := unsafe { &int(r.pcnt.data) }
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		row0 := l.starts[chi]
		fa_pack_codes(ch, fp, row0, mut codes)
		for i in 0 .. ch.rows {
			c := unsafe { pcode[i] }
			unsafe {
				if pcn[c] == 0 {
					pfs[c] = u32(row0 + i + 1)
				}
				pcn[c]++
				ppc[c >> sh]++
			}
		}
		for q, tp in tops {
			rc := ch.col(p.exprs[fp.cols[tp.ci]].field)
			if !fa_drun_top_chunk(rc, pcode, ch.rows, r.tk[q], r.tn[q], tp.t, tp.desc) {
				r.bad = true
				r.top_bail = true
				return r
			}
		}
		for k in 0 .. ni {
			rc := ch.col(p.exprs[fp.cols[icols[k]]].field)
			if fi.sum[k] {
				for i in 0 .. ch.rows {
					v := rc.int_value(i)
					if v > fa_drun_abs || v < -fa_drun_abs {
						r.bad = true
						return r
					}
					unsafe {
						pis[pcode[i] * ni + k] += v
					}
				}
			}
			// a maximum and a minimum are the same in any order: exact, with no bound
			if fi.max[k] {
				for i in 0 .. ch.rows {
					v := rc.int_value(i)
					unsafe {
						y := pcode[i] * ni + k
						if v > pmx[y] {
							pmx[y] = v
						}
					}
				}
			}
			if fi.min[k] {
				for i in 0 .. ch.rows {
					v := rc.int_value(i)
					unsafe {
						y := pcode[i] * ni + k
						if v < pmn[y] {
							pmn[y] = v
						}
					}
				}
			}
		}
	}
	return r
}

// fa_drun_top_chunk folds a chunk's float cells into their codes' kept N (pk: code * t + j, pn: the
// count a code keeps), a stable insertion as fa_fold_range's top-N; false on a NaN or a signed zero.
@[direct_array_access]
fn fa_drun_top_chunk(rc &cx.Column, pcode &i64, rows int, pk &f64, pn &u8, t int, desc bool) bool {
	for i in 0 .. rows {
		v := rc.float_value(i)
		if math.is_nan(v) || (v == 0.0 && math.signbit(v)) {
			return false
		}
		unsafe {
			c := int(pcode[i])
			base := c * t
			m := int(pn[c])
			mut at := m
			for at > 0 && (if desc { v > pk[base + at - 1] } else { v < pk[base + at - 1] }) {
				at--
			}
			if at >= t {
				continue
			}
			mut q := if m < t { m } else { t - 1 }
			for q > at {
				pk[base + q] = pk[base + q - 1]
				q--
			}
			pk[base + at] = v
			if m < t {
				pn[c] = u8(m + 1)
			}
		}
	}
	return true
}

// fa_drun_list writes chunks [c_lo, c_hi)'s rows into their code ranges' runs from `start`, in row
// order: the row's code and each float column's (fcols) cell.
fn fa_drun_list(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, fcols []int, c_lo int, c_hi int, sh u32, start []int, rcode []u32, rf [][]f64) {
	mut cur := start.clone()
	pc := unsafe { &int(cur.data) }
	prc := unsafe { &u32(rcode.data) }
	mut at := fa_unfilled[int](cx.chunk_rows_max)
	pat := unsafe { &int(at.data) }
	mut codes := fa_unfilled[i64](cx.chunk_rows_max)
	pcode := unsafe { &i64(codes.data) }
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		fa_pack_codes(ch, fp, l.starts[chi], mut codes)
		for i in 0 .. ch.rows {
			c := unsafe { pcode[i] }
			unsafe {
				pp := int(c >> sh)
				j := pc[pp]
				pc[pp] = j + 1
				pat[i] = j
				prc[j] = u32(c)
			}
		}
		for k, ci in fcols {
			rc := ch.col(p.exprs[fp.cols[ci]].field)
			pf := unsafe { &f64(rf[k].data) }
			for i in 0 .. ch.rows {
				unsafe {
					pf[pat[i]] = rc.float_value(i)
				}
			}
		}
	}
}

// fa_drun_fold answers the groups of codes [c0, c1): each code some worker saw is a group (in
// first-row order), its rows, first row and int sums joined over the workers; the range's run
// (entries [e0, e1) of rcode / rf, in row order) folds its float outputs.
fn fa_drun_fold(fp &FaPlan, ws []FaDrunW, icols []int, fi &FaDrunI, fcols []int, tops []FaDrunTop, c0 int, c1 int, rcode []u32, rf [][]f64, e0 int, e1 int) &FaLocal {
	nc := fp.cols.len
	ni := icols.len
	nw := ws.len
	mut lo := &FaLocal{}
	mut lmap := []int{len: c1 - c0}
	// the range's groups in first-row order, as a partition's walk opens them (fa_part_bits reads
	// each partition's first rows ascending): each seen code's first row and offset in one word
	mut ord := []u64{}
	for c in c0 .. c1 {
		mut first := u32(0)
		for w in 0 .. nw {
			if ws[w].cnt[c] != 0 {
				first = ws[w].fst[c]
				break
			}
		}
		if first != 0 {
			ord << (u64(first - 1) << 32) | u64(c - c0)
		}
	}
	ord.sort()
	mut g := FaGroups{
		n:      ord.len
		first:  []int{len: ord.len}
		counts: []int{len: ord.len}
		isum:   []i64{len: ord.len * nc}
		inn:    []int{len: ord.len * nc}
	}
	for gi, fc in ord {
		c := c0 + int(fc & 0xffffffff)
		lmap[c - c0] = gi + 1
		g.first[gi] = int(fc >> 32)
		mut tot := 0
		for w in 0 .. nw {
			tot += int(ws[w].cnt[c])
		}
		g.counts[gi] = tot
		for k in 0 .. ni {
			mut s := i64(0)
			for w in 0 .. nw {
				s += ws[w].isum[c * ni + k]
			}
			g.isum[gi * nc + icols[k]] = s
			g.inn[gi * nc + icols[k]] = tot
		}
	}
	answers := fa_answers(fp, g.n)
	mut done := []bool{len: fp.outs.len}
	// an int column's outputs that fa_fold_range would read from a layout (a column with a [$max]
	// or [$min] is laid out in the plan): each answered here from the workers' folds
	for oi, o in fp.outs {
		if o.op !in [.sum, .mean, .max, .min] || fp.flt[o.col] {
			continue
		}
		if o.op in [.sum, .mean] && fp.isum[o.col] {
			continue
		}
		k := icols.index(o.col)
		mut a := answers[oi]
		for gi, fc in ord {
			c := c0 + int(fc & 0xffffffff)
			y := c * ni + k
			match o.op {
				.sum {
					a.ints[gi] = g.isum[gi * nc + o.col]
				}
				.mean {
					// every prefix under 2^53 (fa_drun_abs): the layout's left fold is this quotient
					a.flts[gi] = f64(g.isum[gi * nc + o.col]) / f64(g.counts[gi])
				}
				.max {
					mut m := min_i64
					for w in 0 .. nw {
						if ws[w].cnt[c] != 0 && ws[w].imax[y] > m {
							m = ws[w].imax[y]
						}
					}
					a.ints[gi] = m
				}
				else {
					mut m := max_i64
					for w in 0 .. nw {
						if ws[w].cnt[c] != 0 && ws[w].imin[y] < m {
							m = ws[w].imin[y]
						}
					}
					a.ints[gi] = m
				}
			}
		}
		done[oi] = true
	}
	// G8-A: each walk-folded top-N, the workers' kept values merged by code (in worker order, each
	// kept run in its order; equal floats are the same value, so any order of merging is one answer)
	for q, tp in tops {
		mut a := answers[tp.oi]
		t := tp.t
		for gi, fc in ord {
			c := c0 + int(fc & 0xffffffff)
			base := gi * t
			mut m := 0
			for w in 0 .. nw {
				pk := ws[w].tk[q]
				kn := int(unsafe { ws[w].tn[q][c] })
				for j in 0 .. kn {
					v := unsafe { pk[c * t + j] }
					mut at := m
					for at > 0 && (if tp.desc { v > a.flts[base + at - 1] } else { v < a.flts[base + at - 1] }) {
						at--
					}
					if at >= t {
						// a kept run is in order: the rest of it is no better
						break
					}
					mut y := if m < t { m } else { t - 1 }
					for y > at {
						a.flts[base + y] = a.flts[base + y - 1]
						y--
					}
					a.flts[base + at] = v
					if m < t {
						m++
					}
				}
			}
			a.lens[gi] = m
		}
		done[tp.oi] = true
	}
	plm := unsafe { &int(lmap.data) }
	prc := unsafe { &u32(rcode.data) }
	for oi, o in fp.outs {
		if o.op !in [.sum, .mean] || !fp.flt[o.col] {
			continue
		}
		k := fcols.index(o.col)
		pf := unsafe { &f64(rf[k].data) }
		mut a := answers[oi]
		if o.op == .mean {
			// the layout's mean: the left fold of the group's cells in row order, over its count
			mut s := []f64{len: g.n}
			ps := unsafe { &f64(s.data) }
			for j in e0 .. e1 {
				unsafe {
					gi := plm[int(prc[j]) - c0] - 1
					ps[gi] += pf[j]
				}
			}
			for gi in 0 .. g.n {
				a.flts[gi] = s[gi] / f64(g.counts[gi])
			}
		} else {
			// RULING SUM-270 (a): fixed blocks of 65,536 of the group's cells in row order
			mut s := new_fblock_sums(g.n)
			for j in e0 .. e1 {
				gi := unsafe { plm[int(prc[j]) - c0] - 1 }
				s.add(gi, unsafe { pf[j] })
			}
			for gi in 0 .. g.n {
				a.flts[gi] = s.sum(gi)
			}
		}
		done[oi] = true
	}
	mut lays := []&FaLayout{cap: nc}
	for _ in 0 .. nc {
		lays << &FaLayout{}
	}
	// a float column another output reads in order (a top-N): its cells laid out by group from the
	// range's run, each group's in row order, as fa_irun_fold lays them out
	mut lay_of := []bool{len: nc}
	for oi, o in fp.outs {
		if !done[oi] && o.op == .top {
			lay_of[o.col] = true
		}
	}
	if lay_of.any(it) {
		g.offs = []int{len: g.n + 1}
		for gi in 0 .. g.n {
			g.offs[gi + 1] = g.offs[gi] + g.counts[gi]
		}
		for k, ci in fcols {
			if !lay_of[ci] {
				continue
			}
			mut ly := &FaLayout{}
			ly.flts = fa_unfilled[f64](e1 - e0)
			mut slot := g.offs[..g.n].clone()
			psl := unsafe { &int(slot.data) }
			pl := unsafe { &f64(ly.flts.data) }
			pf := unsafe { &f64(rf[k].data) }
			for j in e0 .. e1 {
				unsafe {
					gi := plm[int(prc[j]) - c0] - 1
					pl[psl[gi]] = pf[j]
					psl[gi]++
				}
			}
			lays[ci] = ly
		}
	}
	fa_fold_range(fp, &g, lays, 0, g.n, answers, done)
	for a in answers {
		if a.bail {
			lo.bail = true
			return lo
		}
	}
	lo.g = g
	lo.answers = answers
	return lo
}

// fa_drun_groups answers the groups of a packed key fa_drun_ok accepts on t workers, or none when
// the workers' arrays would be longer than the rows, an int cell is past ±fa_drun_abs, or the rows
// pass 2^31: the run route answers then.
fn fa_drun_groups(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, t int) ?(FaGroups, []&FaAnswer) {
	return fa_drun_groups_sel(l, p, fp, t, unsafe { nil })
}

// fa_drun_groups_sel is fa_drun_groups over the rows selection `sel` keeps (nil: every row;
// cx-core-code#273 slice 2, fused_sel_agg.v): the walk keeps each chunk's rows and the listing
// reads only those.
fn fa_drun_groups_sel(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, t int, sel &FaSel) ?(FaGroups, []&FaAnswer) {
	nch := l.chunks.len
	total := l.starts[nch]
	if nch == 0 || i64(total) >= i64(1) << 31 {
		return none
	}
	w := if t > nch { nch } else { t }
	// the workers' arrays together no longer than the rows (a wide span over few rows: the run route)
	if (i64(1) << u32(fp.pbits)) * i64(w) > i64(total) {
		return none
	}
	// G8-A: the top-N outputs the walk folds by code (none over a selection's rows); their columns
	// are not listed
	mut tops := if isnil(sel) { fa_drun_tops(fp) } else { []FaDrunTop{} }
	// the workers' kept values together at most two a row (8 * N bytes a code a worker): past that
	// the listing (12 bytes a row) is the smaller, as before
	mut kept := i64(0)
	for tp in tops {
		kept += (i64(1) << u32(fp.pbits)) * i64(w) * i64(tp.t)
	}
	if kept > i64(total) * 2 {
		tops = []FaDrunTop{}
	}
	mut icols := []int{}
	mut fcols := []int{}
	for ci in 0 .. fp.cols.len {
		if fp.flt[ci] {
			if !tops.any(it.ci == ci) {
				fcols << ci
			}
		} else {
			icols << ci
		}
	}
	// the code ranges: a power of two, at least four a worker, each 1 << sh codes
	mut pb := 0
	for (1 << u32(pb)) < w * 4 && pb < fp.pbits {
		pb++
	}
	np := 1 << u32(pb)
	sh := u32(fp.pbits - pb)
	mut ws := []FaDrunW{len: w}
	fi := fa_drun_ints(fp, icols)
	fw_run_part(w, fn [l, p, fp, icols, fi, tops, nch, w, np, sh, sel, mut ws] (i int) {
		if isnil(sel) {
			ws[i] = fa_drun_walk(l, p, fp, icols, &fi, tops, nch * i / w, nch * (i + 1) / w, np, sh)
		} else {
			ws[i] = fa_drun_walk_sel(l, p, fp, icols, &fi, nch * i / w, nch * (i + 1) / w, np, sh,
				sel)
		}
	})
	for x in ws {
		if x.bad {
			if !x.sel_bail && !x.top_bail {
				g_fa_drun_bails++
			}
			fa_drun_free(ws)
			return none
		}
	}
	// range pp's rows: worker 0's, then worker 1's, ... — in row order
	mut starts := [][]int{len: w, init: []int{len: np}}
	mut poff := []int{len: np + 1}
	mut at := 0
	for pp in 0 .. np {
		poff[pp] = at
		for i in 0 .. w {
			starts[i][pp] = at
			at += ws[i].pcnt[pp]
		}
	}
	poff[np] = at
	// kept rows too few for a fused pass, or past the selection's bound (computed bindings over
	// most of the list): the passes before answer, as fl_agg_filtered's gather does
	if !isnil(sel) && (at < fused_min_rows || at > sel.most) {
		fa_drun_free(ws)
		return none
	}
	mut rcode := []u32{}
	mut rf := [][]f64{len: fcols.len}
	if fcols.len > 0 {
		// the listed rows: every row, or the kept ones (at)
		rcode = fa_unfilled[u32](at)
		for k in 0 .. fcols.len {
			rf[k] = fa_unfilled[f64](at)
		}
		mut lok := []bool{len: w, init: true}
		fw_run_part(w, fn [l, p, fp, fcols, nch, w, sh, starts, rcode, rf, sel, ws, mut lok] (i int) {
			if isnil(sel) {
				fa_drun_list(l, p, fp, fcols, nch * i / w, nch * (i + 1) / w, sh, starts[i], rcode, rf)
			} else {
				lok[i] = fa_drun_list_sel(l, p, fp, fcols, nch * i / w, nch * (i + 1) / w, sh, starts[i], rcode, rf, ws[i], sel)
			}
		})
		if lok.any(!it) {
			fa_drun_free(ws)
			return none
		}
	}
	span := 1 << u32(fp.pbits)
	mut locs := []&FaLocal{len: np, init: unsafe { nil }}
	fw_run_part(np, fn [fp, ws, icols, fi, fcols, tops, sh, span, rcode, rf, poff, mut locs] (pp int) {
		c0 := pp << sh
		c1 := if (pp + 1) << sh > span { span } else { (pp + 1) << sh }
		locs[pp] = fa_drun_fold(fp, ws, icols, &fi, fcols, tops, c0, c1, rcode, rf, poff[pp],
			poff[pp + 1])
	})
	fa_drun_free(ws)
	g_fa_drun_runs++
	g_fa_drun_tops += u64(tops.len)
	return fa_part_merge(fp, locs, total, t)
}
