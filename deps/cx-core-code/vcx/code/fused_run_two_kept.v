@[has_globals]
module code

import cx
import os

// fused_run_two_kept.v — cx-core-code#309 piece 127 (run_two_kept; cx pivots TPC-H q21's $lates,
// cx build --native): a grouping by one int key with [where]s before its group-by whose one read
// column is counted distinct,
//
//   [?to-map [?for [in $l $li] [where [> $l.l_receiptdate $l.l_commitdate]] [= $s $l.l_suppkey]
//             [group-by $l.l_orderkey] [yield ($key, [$count [$distinct $group/s]])]]]
//
// went through fl_agg_filtered's three steps: every kept row listed (fs_kept_rows_cmp — the
// workers' rows joined into one array on the caller's thread), the key and the counted column
// gathered from those rows into a list of their own (fj_gather_on), and that list walked twice by
// fa_run_two (its groups counted, then filled). In a profile of q21 x30 (cell box-p-cea50, cx build
// --native, box-p arm64) the caller's thread read 22 samples joining the kept rows and 34 in the
// gather, of the query window's 391.
//
// When the kept rows' keys arrive in non-decreasing order (lineitem by l_orderkey) a group is a
// run of kept rows, so each worker reads its chunks' kept rows (fs_keep_chunk, the selection's own
// kernels) and writes its groups as it meets them — key, first row, rows and distinct values
// (FaTwo1, fa_two_fill1's) — into an array of its own; the ranges' groups are then copied to their
// places on the workers. A range whose first key is the last key of the range before it continues
// that group: its rows are added and the group's distinct values counted again over both ranges'
// values (each range keeps its first and its last group's values for that). A kept key below the
// one before it — in a range or across two — and the passes above answer, as before. The groups,
// their order and every cell are those passes'; both tiers read this one pass.

// g_fa_two_kept counts the groupings answered so (fused_run_two_kept_test.v). fa_two_kept_env_off
// (CX_FUSED_RUN_TWO_KEPT=0) and g_fa_two_kept_off (a test's): the kept rows listed and gathered,
// as before (a measurement reads both).
__global g_fa_two_kept = u64(0)
__global g_fa_two_kept_off = false

const fa_two_kept_env_off = os.getenv('CX_FUSED_RUN_TWO_KEPT') == '0'

// FaTkG is one group a range wrote: its key, its distinct values' count, its first row and its rows.
struct FaTkG {
mut:
	key   i64
	dist  i64
	first int
	cnt   int
}

// FaTkPart is one worker's `n` groups over its chunks' kept rows, in row order, with its kept
// rows' count, the values of its first group (`fvals`) and — of two groups or more — of its last
// (`lvals`): the distinct ones of up to fa_two_small, else every one. Or a bail (a column the
// kernels do not read, a [where] the walker decides, a key out of order). `gs` has room for a
// group a row of the range and is not zero-filled: paged scratch of the worker's own (`scr`,
// fa_scratch — no growth, no zero fill and no allocation under the heap's lock; only the pages
// its groups reach are written), unmapped by fa_run_two_kept once the groups are copied.
struct FaTkPart {
mut:
	bail  bool
	kept  int
	n     int
	gs    []FaTkG
	scr   FaScratch
	fvals []i64
	lvals []i64
}

// vals answers the open group's values: the distinct ones, or (isbig) every one met.
fn (d &FaTwo1) vals() []i64 {
	if d.isbig {
		return d.big.clone()
	}
	mut a := []i64{len: d.nb}
	for y in 0 .. d.nb {
		a[y] = d.small[y]
	}
	return a
}

// fa_tk_col answers whether the kernel reads column `c`: ints, every cell a value, at a width
// fa_int_cell reads.
@[inline]
fn fa_tk_col(c &cx.Column) bool {
	return c.kind() == .integer && c.scalar_type() == .int_type && c.all_valid()
		&& c.width() in [1, 2, 4, 8] && !isnil(c.values_ptr())
}

// fa_tk_distinct answers the distinct values of `vs` (sorted in place).
@[direct_array_access]
fn fa_tk_distinct(mut vs []i64) i64 {
	if vs.len == 0 {
		return 0
	}
	vs.sort()
	mut k := 1
	for x in 1 .. vs.len {
		if vs[x] != vs[x - 1] {
			k++
		}
	}
	return i64(k)
}

// fa_tk_range reads the kept rows of chunks [c_lo, c_hi) of `l` (the [where]s of `sf`, the
// comparisons `cmps`) and writes their groups by key field `kf`, each with its distinct values of
// field `df`.
@[direct_array_access]
fn fa_tk_range(l &cx.ShapedRecordList, sf &SfPlan, cmps []FlCmp, kf int, df int, c_lo int, c_hi int) FaTkPart {
	mut pt := FaTkPart{}
	mut sel := []int{}
	lead := fcr_lead(cmps)
	mut rks := []&FcrRank{cap: lead}
	for _ in 0 .. lead {
		rks << &FcrRank{}
	}
	mut sftabs := sf_tabs_of()
	mut d := FaTwo1{
		big: []i64{cap: 64}
	}
	// the range's rows: room for a group a row
	mut total := 0
	for ci in c_lo .. c_hi {
		total += l.chunks[ci].rows
	}
	// (piece P19 stmt-scratch-tmp: under fa_scratch's least the arena's, not the heap's)
	pt.gs = st_scratch[FaTkG](mut pt.scr, total)
	mut n := 0
	mut last := i64(0)
	mut cnt := 0
	for ci in c_lo .. c_hi {
		ch := l.chunks[ci]
		if ch.rows == 0 {
			continue
		}
		kc := ch.col(kf)
		dc := ch.col(df)
		if !fa_tk_col(kc) || !fa_tk_col(dc) {
			pt.scr.release()
			return FaTkPart{
				bail: true
			}
		}
		if sel.len < ch.rows {
			sel = st_tmp[int](ch.rows)
		}
		ps := unsafe { &int(sel.data) }
		m := fs_keep_chunk(ch, sf, cmps, ps, rks, mut sftabs)
		if m < 0 {
			pt.scr.release()
			return FaTkPart{
				bail: true
			}
		}
		pt.kept += m
		kp := kc.values_ptr()
		kw := kc.width()
		vp := dc.values_ptr()
		vw := dc.width()
		row0 := l.starts[ci]
		unsafe {
			pg := &FaTkG(pt.gs.data)
			for k in 0 .. m {
				i := ps[k]
				v := fa_int_cell(kp, kw, i)
				x := fa_int_cell(vp, vw, i)
				if n > 0 && v == last {
					cnt++
					d.put(x)
					continue
				}
				if n > 0 {
					if v < last {
						pt.scr.release()
						return FaTkPart{
							bail: true
						}
					}
					pg[n - 1].cnt = cnt
					pg[n - 1].dist = i64(d.count())
					if n == 1 {
						pt.fvals = d.vals()
					}
				}
				pg[n] = FaTkG{
					key:   v
					first: row0 + i
				}
				n++
				last = v
				cnt = 1
				d.open()
				d.put(x)
			}
		}
	}
	pt.n = n
	if n > 0 {
		unsafe {
			pg := &FaTkG(pt.gs.data)
			pg[n - 1].cnt = cnt
			pg[n - 1].dist = i64(d.count())
		}
		if n == 1 {
			pt.fvals = d.vals()
		} else {
			pt.lvals = d.vals()
		}
	}
	return pt
}

// fa_run_two_kept answers fl_agg_filtered's comprehension `f` over `l` (plan `p`, its aggregate
// plan `fp0`) from the kept rows' runs, or none: the switch is off, one worker, a key that is not
// one int field, a read column that is not the one counted distinct, a range that bails, kept
// keys out of order, or too few kept rows for a fused pass (the passes above answer).
fn fa_run_two_kept(f cx.ProgramForComp, p &FlPlan, l &cx.ShapedRecordList, env &MatchEnv, fp0 &FaPlan) ?cx.Node {
	if fa_two_kept_env_off || g_fa_two_kept_off || fa_run_two_env_off || g_fa_run_two_off
		|| fa_two_one_env_off || g_fa_two_one_off || fa_runs_off {
		return none
	}
	nch := l.chunks.len
	t := fused_workers(nch)
	if t <= 1 || nch <= 1 {
		return none
	}
	if fp0.parts.len != 1 || fp0.kdict[0] || fp0.ktext[0] || fp0.pack || fp0.cols.len != 1 {
		return none
	}
	for e in p.exprs {
		if !e.is_field() {
			return none
		}
	}
	// the plan as the run pass reads it: the read column counted from its rows, not laid out
	mut fp := FaPlan{
		...*fp0
		lay:  fp0.lay.clone()
		runs: true
	}
	if !fa_run_dis_plan(mut fp) {
		return none
	}
	if fp.rdis.len != 1 || !fp.rdis[0] || fp.lay[0] || fp.isum[0] || fp.flt[0] || fp.nul[0] {
		return none
	}
	done := fa_run_dis_done(&fp)
	mut di := -1
	for oi, o in fp.outs {
		if done[oi] {
			if o.op != .ndistinct || di >= 0 {
				return none
			}
			di = oi
		}
	}
	if di < 0 {
		return none
	}
	kf := fp.parts[0]
	df := p.exprs[fp.cols[0]].field
	mut parts := []FaTkPart{len: t}
	ppp := unsafe { &FaTkPart(parts.data) }
	sfp := &p.sf
	cmps := p.cmps
	fw_run(t, fn [l, sfp, cmps, kf, df, nch, t, ppp] (w int) {
		unsafe {
			ppp[w] = fa_tk_range(l, sfp, cmps, kf, df, nch * w / t, nch * (w + 1) / t)
		}
	})
	// the ranges' scratch is read for the last time by the copy below
	defer {
		for mut pt in parts {
			pt.scr.release()
		}
	}
	// each range's place: after the groups before it, its first group the one before when their
	// keys are one
	mut offs := []int{len: t}
	mut skips := []int{len: t}
	mut total := 0
	mut kept := 0
	mut have := false
	mut lk := i64(0)
	for pi, pt in parts {
		if pt.bail {
			return none
		}
		kept += pt.kept
		n := pt.n
		offs[pi] = total
		if n == 0 {
			continue
		}
		if have {
			if pt.gs[0].key < lk {
				return none
			}
			if pt.gs[0].key == lk {
				skips[pi] = 1
			}
		}
		offs[pi] = total - skips[pi]
		total += n - skips[pi]
		lk = pt.gs[n - 1].key
		have = true
	}
	if kept < fused_min_rows || total == 0 {
		return none
	}
	// every slot is written by the range that opens its group (the ranges' places tile 0 .. total)
	mut g := FaGroups{
		n:      total
		first:  ss_array[int](total)
		counts: ss_array[int](total)
	}
	keys := fp.isseq && !fa_run_size_off
	if keys {
		g.dkeys = ss_array[i64](total)
	}
	answers := fa_answers_un(&fp, total, done)
	if answers[di].ints.len != total {
		return none
	}
	pf := unsafe { &int(g.first.data) }
	pc := unsafe { &int(g.counts.data) }
	pa := unsafe { &i64(answers[di].ints.data) }
	mut pk := &i64(unsafe { nil })
	if keys {
		pk = unsafe { &i64(g.dkeys.data) }
	}
	fw_run(t, fn [ppp, offs, skips, pf, pc, pa, pk] (pi int) {
		unsafe {
			pt := &ppp[pi]
			sg := &FaTkG(pt.gs.data)
			o := offs[pi]
			for x in skips[pi] .. pt.n {
				e := sg[x]
				pf[o + x] = e.first
				pc[o + x] = e.cnt
				pa[o + x] = e.dist
				if !isnil(pk) {
					pk[o + x] = e.key
				}
			}
		}
	})
	// a group two ranges or more share: its rows summed, its distinct values counted over the
	// ranges' values
	mut acc := []i64{}
	mut acc_cnt := 0
	mut slot := -1
	mut joint := false
	for pi in 0 .. t {
		pt := parts[pi]
		n := pt.n
		if n == 0 {
			continue
		}
		if skips[pi] == 1 {
			acc << pt.fvals
			acc_cnt += pt.gs[0].cnt
			joint = true
			if n == 1 {
				continue
			}
		}
		if joint {
			unsafe {
				pc[slot] = acc_cnt
				pa[slot] = fa_tk_distinct(mut acc)
			}
			joint = false
		}
		slot = offs[pi] + n - 1
		acc = if n == 1 { pt.fvals.clone() } else { pt.lvals.clone() }
		acc_cnt = pt.gs[n - 1].cnt
	}
	if joint {
		unsafe {
			pc[slot] = acc_cnt
			pa[slot] = fa_tk_distinct(mut acc)
		}
	}
	g_fa_two_kept++
	g_fa_two_one++
	g_fa_run_two++
	g_fa_run_distinct++
	g_fa_run_groups++
	// the other outputs' folds (an arithmetic of the counts), the groups split over the workers
	// (fa_run_two's)
	lays := [&FaLayout{}]
	folds := fp.outs.any(!(it.op in [.key, .nth, .kcast, .count, .alias, .post]
		|| (it.op == .sum && fp.isum[it.col] && !fp.nul[it.col])))
	if folds {
		rt := if t < g.n { t } else { g.n }
		fpp := &fp
		gp := &g
		if rt <= 1 {
			fa_fold_range(fpp, gp, lays, 0, g.n, answers, done)
		} else {
			fw_run(rt, fn [fpp, gp, lays, rt, answers, done] (w int) {
				fa_fold_range(fpp, gp, lays, gp.n * w / rt, gp.n * (w + 1) / rt, answers, done)
			})
		}
		for a in answers {
			if a.bail {
				return none
			}
		}
	}
	return fa_agg_finish(f, l, env, fp, g, answers, t)
}
