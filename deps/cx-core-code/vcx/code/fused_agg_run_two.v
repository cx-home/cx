@[has_globals]
module code

import cx
import os

// fused_agg_run_two.v — cx-core-code#309 piece 94 (run_two; cx pivots TPC-H q21's $supps and
// $lates, cx build --native): a grouping by an int key in order (FaPlan.runs) whose read columns
// are all counted distinct from the column (FaPlan.rdis: no layout, no int sum) is answered in two
// walks of the key column with no block a range and no merge.
//
// The range pass opened each range's groups in the range's own paged block (fa_scan: key, first
// row, count — 16 bytes a group on fresh pages), copied every range's groups to their merged
// places (fa_run_merge: 16 more bytes a group on fresh pages) and then walked the merged groups
// again, reading each group's first row and count back, for the distinct counts
// (fa_run_dis_range). At SF1 q21 groups 6 million and ~3.8 million rows into ~1.5 and ~1.4
// million groups: in a profile of q21 x20 (cell box-1-cea43, cx build --native, box-1 arm64) the
// workers' samples read fa_run_dis_range 843, the merge's copies 746, fa_scan 544, mmap 151.
//
// A row opens a group when its key differs from the row before it — the row before a range's
// first too, which the range's worker reads from the chunk before — so the groups a range opens
// are counted with no state shared (fa_two_count) and every group's place is the sum of the
// ranges' counts before it. Each worker then writes its groups' keys, first rows, counts and
// distinct counts straight into the answer's arrays (fa_two_fill): a group belongs to the range
// its first row is in; the worker skips the rows of a run the range before opened and follows
// its own last run past the range's end. The groups, their order and every cell are the range
// pass's; both tiers read this one pass.

// g_fa_run_two counts the groupings answered so (fused_run_two_test.v). fa_run_two_env_off
// (CX_FUSED_RUN_TWO=0) and g_fa_run_two_off (a test's): the range pass and its merge, as before
// (a measurement reads both).
__global g_fa_run_two = u64(0)
__global g_fa_run_two_off = false

const fa_run_two_env_off = os.getenv('CX_FUSED_RUN_TWO') == '0'

// fa_two_small — a group's distinct values up to this many are kept apart and compared pairwise
// (fa_run_dis_range's bound); a group of more keeps every further value and is sorted at its end.
const fa_two_small = 16

// FaTwoDis is one distinct count of a worker's walk: the output's cells, the chunk's values of
// its column and the open group's values (the first fa_two_small distinct; once `big`, every value
// after them as met).
struct FaTwoDis {
mut:
	field int
	pa    &i64 = unsafe { nil }
	vp    voidptr
	vw    int
	buf   []i64
	nb    int
	big   bool
}

// push appends v to the open group's values.
@[direct_array_access; inline]
fn (mut d FaTwoDis) push(v i64) {
	if d.nb == d.buf.len {
		mut nb := []i64{len: d.buf.len * 2}
		unsafe { vmemcpy(nb.data, d.buf.data, d.nb * int(sizeof(i64))) }
		d.buf = nb
	}
	d.buf[d.nb] = v
	d.nb++
}

// add takes rows [i, j) of the chunk's values into the open group's.
@[direct_array_access]
fn (mut d FaTwoDis) add(i int, j int) {
	for x in i .. j {
		v := fa_int_cell(d.vp, d.vw, x)
		if d.big {
			d.push(v)
			continue
		}
		mut seen := false
		for y in 0 .. d.nb {
			if d.buf[y] == v {
				seen = true
				break
			}
		}
		if !seen {
			if d.nb == fa_two_small {
				d.big = true
			}
			d.push(v)
		}
	}
}

// count answers the open group's distinct values.
@[direct_array_access]
fn (mut d FaTwoDis) count() int {
	if !d.big {
		return d.nb
	}
	mut s := unsafe { d.buf[..d.nb] }
	s.sort()
	mut k := 1
	for x in 1 .. d.nb {
		if s[x] != s[x - 1] {
			k++
		}
	}
	return k
}

// fa_run_two_ok answers whether fa_run_two answers the plan's grouping over `l`: a key in order,
// one read column at least, every read column an int column with no null cell counted distinct
// from the column and nothing else (no layout, no int sum), and in every chunk the key's and
// those columns' cells readable at their width.
fn fa_run_two_ok(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan) bool {
	if fa_run_two_env_off || g_fa_run_two_off || !fp.runs || fp.parts.len != 1 {
		return false
	}
	nc := fp.cols.len
	if nc == 0 || fp.rdis.len != nc {
		return false
	}
	for ci in 0 .. nc {
		if !fp.rdis[ci] || fp.lay[ci] || fp.isum[ci] || fp.flt[ci] || fp.nul[ci] {
			return false
		}
	}
	mut fields := [fp.parts[0]]
	for ci in 0 .. nc {
		fields << p.exprs[fp.cols[ci]].field
	}
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		for f in fields {
			c := ch.col(f)
			if c.width() !in [1, 2, 4, 8] || isnil(c.values_ptr()) {
				return false
			}
		}
	}
	return true
}

// fa_two_prev answers the key of the last row before chunk c_lo, and whether there is one.
fn fa_two_prev(l &cx.ShapedRecordList, f int, c_lo int) (i64, bool) {
	for chi := c_lo - 1; chi >= 0; chi-- {
		ch := l.chunks[chi]
		if ch.rows > 0 {
			c := ch.col(f)
			return fa_int_cell(c.values_ptr(), c.width(), ch.rows - 1), true
		}
	}
	return i64(0), false
}

// fa_two_count answers the groups chunks [c_lo, c_hi) of key field `f` open: the rows whose key
// differs from the row before them (the list's first row opens one).
@[direct_array_access]
fn fa_two_count(l &cx.ShapedRecordList, f int, c_lo int, c_hi int) int {
	mut prev, mut have := fa_two_prev(l, f, c_lo)
	mut n := 0
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		rows := ch.rows
		if rows == 0 {
			continue
		}
		c := ch.col(f)
		kp := c.values_ptr()
		kw := c.width()
		mut i0 := 0
		if !have {
			prev = fa_int_cell(kp, kw, 0)
			have = true
			n++
			i0 = 1
		}
		unsafe {
			if kw == 4 {
				pv := &i32(kp)
				for i in i0 .. rows {
					v := i64(pv[i])
					if v != prev {
						n++
					}
					prev = v
				}
			} else if kw == 8 {
				pv := &i64(kp)
				for i in i0 .. rows {
					v := pv[i]
					if v != prev {
						n++
					}
					prev = v
				}
			} else {
				for i in i0 .. rows {
					v := fa_int_cell(kp, kw, i)
					if v != prev {
						n++
					}
					prev = v
				}
			}
		}
	}
	return n
}

// fa_two_run_end answers the first row after `i` of a chunk's `rows` key cells whose key is not v.
@[direct_array_access; inline]
fn fa_two_run_end(kp voidptr, kw int, i int, rows int, v i64) int {
	mut j := i + 1
	unsafe {
		if kw == 4 {
			pv := &i32(kp)
			for j < rows && i64(pv[j]) == v {
				j++
			}
		} else if kw == 8 {
			pv := &i64(kp)
			for j < rows && pv[j] == v {
				j++
			}
		} else {
			for j < rows && fa_int_cell(kp, kw, j) == v {
				j++
			}
		}
	}
	return j
}

// fa_two_fill writes the groups chunks [c_lo, c_hi) of key field `f` open — groups [g0, g1) of
// the answer, as fa_two_count counted them — their keys at pk (nil: none kept), first rows at pf,
// counts at pc, and for distinct count x the group's distinct values of field dfs[x] at dps[x].
// It skips the leading rows of a run the range before opened and follows its last run through
// the chunks after the range. False when the groups met are not g1 - g0.
@[direct_array_access]
fn fa_two_fill(l &cx.ShapedRecordList, f int, c_lo int, c_hi int, g0 int, g1 int, pkv voidptr, pf &int, pc &int, dfs []int, dps []voidptr) bool {
	pk := unsafe { &i64(pkv) }
	nch := l.chunks.len
	nd := dfs.len
	mut ds := []FaTwoDis{len: nd}
	for x in 0 .. nd {
		ds[x].field = dfs[x]
		ds[x].pa = unsafe { &i64(dps[x]) }
		ds[x].buf = []i64{len: 64}
	}
	mut prev, mut have := fa_two_prev(l, f, c_lo)
	mut gi := g0 - 1
	mut open := false
	mut cnt := 0
	mut chi := c_lo
	for chi < nch {
		tail := chi >= c_hi
		if tail && !open {
			break
		}
		ch := l.chunks[chi]
		rows := ch.rows
		if rows == 0 {
			chi++
			continue
		}
		c := ch.col(f)
		kp := c.values_ptr()
		kw := c.width()
		for x in 0 .. nd {
			dc := ch.col(ds[x].field)
			ds[x].vp = dc.values_ptr()
			ds[x].vw = dc.width()
		}
		row := l.starts[chi]
		mut i := 0
		for i < rows {
			v := fa_int_cell(kp, kw, i)
			if !have || v != prev {
				if open {
					unsafe {
						pc[gi] = cnt
						for x in 0 .. nd {
							ds[x].pa[gi] = i64(ds[x].count())
						}
					}
					open = false
				}
				if tail {
					break
				}
				gi++
				if gi >= g1 {
					return false
				}
				open = true
				cnt = 0
				unsafe {
					if !isnil(pk) {
						pk[gi] = v
					}
					pf[gi] = row + i
				}
				for x in 0 .. nd {
					ds[x].nb = 0
					ds[x].big = false
				}
				prev = v
				have = true
			}
			j := fa_two_run_end(kp, kw, i, rows, v)
			if open {
				cnt += j - i
				for x in 0 .. nd {
					ds[x].add(i, j)
				}
			}
			i = j
		}
		if tail && !open {
			break
		}
		chi++
	}
	if open {
		unsafe {
			pc[gi] = cnt
			for x in 0 .. nd {
				ds[x].pa[gi] = i64(ds[x].count())
			}
		}
	}
	return gi + 1 == g1
}

// fa_run_two answers the groups and the folded outputs of a grouping fa_run_two_ok admits, on t
// workers by chunk range: the ranges' groups counted, then written in place with their distinct
// counts. none when a range met other groups than it counted (the passes after answer).
fn fa_run_two(l &cx.ShapedRecordList, p &FlPlan, fp &FaPlan, t int) ?(FaGroups, []&FaAnswer) {
	nc := fp.cols.len
	nch := l.chunks.len
	f := fp.parts[0]
	mut los := []int{len: t}
	mut his := []int{len: t}
	for w in 0 .. t {
		los[w] = nch * w / t
		his[w] = nch * (w + 1) / t
	}
	mut ns := []int{len: t}
	pn := unsafe { &int(ns.data) }
	fw_run(t, fn [l, f, los, his, pn] (w int) {
		unsafe {
			pn[w] = fa_two_count(l, f, los[w], his[w])
		}
	})
	mut offs := []int{len: t + 1}
	for w in 0 .. t {
		offs[w + 1] = offs[w] + ns[w]
	}
	total := offs[t]
	// every slot of the groups' arrays and of the distinct counts' cells is written by the range
	// that opens its group (the ranges' places tile 0 .. total): none is zero-filled
	mut g := FaGroups{
		n:      total
		first:  ss_array[int](total)
		counts: ss_array[int](total)
	}
	keys := fp.isseq && !fa_run_size_off
	if keys {
		g.dkeys = ss_array[i64](total)
	}
	done := fa_run_dis_done(fp)
	answers := fa_answers_un(fp, total, done)
	mut dfs := []int{}
	mut dps := []voidptr{}
	for oi, o in fp.outs {
		if done[oi] {
			if o.op != .ndistinct || answers[oi].ints.len != total {
				fa_why(1)
				return none
			}
			dfs << p.exprs[fp.cols[o.col]].field
			dps << answers[oi].ints.data
		}
	}
	pf := unsafe { &int(g.first.data) }
	pc := unsafe { &int(g.counts.data) }
	mut pk := unsafe { nil }
	if keys {
		pk = g.dkeys.data
	}
	mut oks := []bool{len: t}
	po := unsafe { &bool(oks.data) }
	// cx-core-code#309 piece 106: one distinct count fills by the typed loop (fused_two_one.v)
	one := dfs.len == 1 && !fa_two_one_env_off && !g_fa_two_one_off
	fw_run(t, fn [l, f, los, his, offs, pk, pf, pc, dfs, dps, po, one] (w int) {
		unsafe {
			if one {
				po[w] = fa_two_fill1(l, f, los[w], his[w], offs[w], offs[w + 1], pk, pf, pc,
					dfs[0], &i64(dps[0]))
			} else {
				po[w] = fa_two_fill(l, f, los[w], his[w], offs[w], offs[w + 1], pk, pf, pc, dfs, dps)
			}
		}
	})
	if !oks.all(it) {
		fa_why(2)
		return none
	}
	if one {
		g_fa_two_one++
	}
	g_fa_run_two++
	g_fa_run_distinct++
	// the other outputs' folds (an arithmetic of the counts), the groups split over the workers
	mut lays := []&FaLayout{}
	for _ in 0 .. nc {
		lays << &FaLayout{}
	}
	folds := fp.outs.any(!(it.op in [.key, .nth, .kcast, .count, .alias, .post]
		|| (it.op == .sum && fp.isum[it.col] && !fp.nul[it.col])))
	if folds {
		rt := if t < g.n { t } else { g.n }
		if rt <= 1 {
			fa_fold_range(fp, &g, lays, 0, g.n, answers, done)
		} else {
			gp := &g
			fw_run(rt, fn [fp, gp, lays, rt, answers, done] (w int) {
				fa_fold_range(fp, gp, lays, gp.n * w / rt, gp.n * (w + 1) / rt, answers, done)
			})
		}
		for a in answers {
			if a.bail {
				fa_why(3)
				return none
			}
		}
	}
	return g, answers
}
