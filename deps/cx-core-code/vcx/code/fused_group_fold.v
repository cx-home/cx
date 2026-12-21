@[has_globals]
module code

import cx
import os

// fused_group_fold.v — cx-platform-store#93 (q4: SQL's join + GROUP BY through the store's
// Postgres listener, 1 M orders). The facade writes `SELECT c.city, count(*), sum(o.total) …
// GROUP BY c.city` as
//
//   [?for [in $t-o $orders] [join $customers on [= $t-c.id $t-o.customer_id] as=t-c]
//         [= $sql-1 $t-c.city] [= $sql-2 $t-o.total] [group-by $t-c.city]
//         [yield [row city=[$coalesce [$first $group/sql-1] null] n=[$coalesce $count null]
//                     revenue=[$coalesce [$sum $group/sql-2] null]]]]
//
// The grouped pass (fused_list.v) appended every kept row's value of each read column to its
// group's column (FlCol.push: a node per row for the city, an i64 per row for the total, then
// merged and boxed per group) — the daemon's heap grew to 4 GB over a 5 s loop of the statement.
// Two of the column reads it can answer without the values:
//
// - a column read only as [$first $group/X] (the builtin, not rebound; no directive or pattern
//   after the barrier): the walker's answer is the column's first value, so each range keeps its
//   group's first kept row's value and the merge keeps the first range's (col_first). When X's
//   expression is a key part's, the key's vector is read for it (col_key): no second probe.
// - a summed-only column (for_rest_group_columns' col_sum, no [$avg]) that is a plain int field
//   with no null in any chunk (col_ifold): the walker's [$sum] over it is the checked i64 left fold
//   in row order. Each range folds its rows into one accumulator a group — the sum and the least
//   and greatest prefix — and the merge adds the ranges in chunk order, checking each range's
//   prefixes against the sum before it. Any prefix past the i64 (or a range's own past it)
//   declines: the pass runs again with the column unfolded (fl_groups_refold) and answers as
//   before — the walker's refusal (g_fl_gfold_declined).
//
// The groups' columns then hold the first value, or the sum as the column's partial (FlCol.has_p,
// as FlCol.fold_typed leaves it); the rest — the yield on each group's representative — is the
// walker's as before. Every other column, and the whole pass when no column folds, is unchanged.
// fl_gfold_env_off (CX_FUSED_GROUP_FOLD=0) and g_fl_gfold_off (a test's): no column folds.

__global (
	// g_fl_gfold_runs: the grouped passes that folded a column in the scan
	g_fl_gfold_runs u64
	// g_fl_gfold_declined: the passes whose int fold went past the i64 and ran again unfolded
	g_fl_gfold_declined u64
	// g_fl_gfold_held: the values the last folding pass's ranges held in their folded columns
	g_fl_gfold_held u64
	// g_fl_gfold_key_reuse: the chunks whose first-only column was its key part's vector
	g_fl_gfold_key_reuse u64
	g_fl_gfold_off       bool
)

const fl_gfold_env_off = os.getenv('CX_FUSED_GROUP_FOLD') == '0'

// FlIAcc is a group's folded int column over one range: the sum of its rows' values and the least
// and greatest prefix of that sum (from 0, the empty prefix).
struct FlIAcc {
mut:
	s  i64
	lo i64
	hi i64
}

// fl_gfold_plan answers, per read column of a grouped plan, whether it is read only as
// [$first $group/X] and the key part whose expression is X's (or -1), and whether it is a
// summed-only plain int field the scan folds.
fn fl_gfold_plan(f cx.ProgramForComp, barrier int, spec YieldSpec, env &MatchEnv, binders []string, col_idx []int, col_sum []bool, col_avg []bool, col_expr []int, exprs []FlExpr, key []FlExpr, l &cx.ShapedRecordList) ([]bool, []int, []bool) {
	n := col_idx.len
	mut first := []bool{len: n}
	mut kof := []int{len: n, init: -1}
	mut ifold := []bool{len: n}
	if n == 0 || fl_gfold_env_off || g_fl_gfold_off {
		return first, kof, ifold
	}
	for ci in 0 .. n {
		if col_sum.len > ci && col_sum[ci] && !(col_avg.len > ci && col_avg[ci])
			&& fl_gfold_int_field(l, exprs[col_expr[ci]]) {
			ifold[ci] = true
		}
	}
	if fused_name_rebound('first', env) {
		return first, kof, ifold
	}
	mut w := FreeNameWalk{
		names: map[string]bool{}
		state: unsafe { env.state }
	}
	for i := barrier + 1; i < f.clauses.len; i++ {
		c := f.clauses[i]
		if c.bind in ['first', '\$first'] {
			return first, kof, ifold
		}
		if _ := c.pattern {
			return first, kof, ifold
		}
		if src := c.source {
			w.node(src)
		}
		if e := c.expr {
			w.node(e)
		}
		for k in c.order_keys {
			w.node(k.expr)
		}
	}
	w.node(spec.expr)
	if ve := spec.value_expr {
		w.node(ve)
	}
	if w.capture_all || w.directives > 0 {
		return first, kof, ifold
	}
	for ci, bi in col_idx {
		name := binders[bi]
		nr := w.group_col_n[name]
		if nr > 0 && w.group_first_n[name] == nr && !ifold[ci] {
			first[ci] = true
			for k, e in key {
				if fl_expr_same(exprs[col_expr[ci]], e) {
					kof[ci] = k
					break
				}
			}
		}
	}
	return first, kof, ifold
}

// fl_gfold_int_field answers whether `e` is a plain field of the list that every chunk holds as
// ints with no null, in cells of 1, 2, 4 or 8 bytes (fl_gfold_add reads them in place).
fn fl_gfold_int_field(l &cx.ShapedRecordList, e FlExpr) bool {
	if !e.is_field() || e.lit_flt {
		return false
	}
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		c := ch.col(e.field)
		if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type
			|| c.width() !in [1, 2, 4, 8] || isnil(c.values_ptr()) {
			return false
		}
	}
	return true
}

// fl_expr_same answers whether two kernels read the same values: one field, or one lookup of the
// same key.
fn fl_expr_same(a FlExpr, b FlExpr) bool {
	if a.op != 0 || b.op != 0 || a.lit || b.lit || a.lit_flt || b.lit_flt || a.cast_int != b.cast_int
		|| a.cast_flt != b.cast_flt || !isnil(a.slc) || !isnil(b.slc) || !isnil(a.iff)
		|| !isnil(b.iff) || voidptr(a.lk) != voidptr(b.lk) || a.kids.len != b.kids.len {
		return false
	}
	if isnil(a.lk) {
		return a.kids.len == 0 && a.field == b.field
	}
	for k in 0 .. a.kids.len {
		if !fl_expr_same(a.kids[k], b.kids[k]) {
			return false
		}
	}
	return true
}

// fl_gfold_cols answers the plan's folded columns (first-only or int-folded) and their count.
fn fl_gfold_cols(p &FlPlan, ncol int) ([]bool, int) {
	mut out := []bool{len: ncol}
	mut n := 0
	for ci in 0 .. ncol {
		if (p.col_first.len > ci && p.col_first[ci]) || (p.col_ifold.len > ci && p.col_ifold[ci]) {
			out[ci] = true
			n++
		}
	}
	return out, n
}

// fl_gfold_chunk folds a chunk's kept rows (kp: their indices, nil every row; kg: each one's
// group) into range `g`'s folded columns: a first-only column's group takes its first value, an
// int-folded column's accumulator adds the row's value. false: an int prefix past the i64.
fn fl_gfold_chunk(mut g FlPart, ch &cx.Chunk, p &FlPlan, cv []FlVec, kp &int, nk int, kg []int, ncol int) bool {
	for ci in 0 .. ncol {
		if p.col_ifold.len > ci && p.col_ifold[ci] {
			if g.facc.len < g.cols.len {
				g.facc << []FlIAcc{len: g.cols.len - g.facc.len}
			}
			c := ch.col(p.exprs[p.col_expr[ci]].field)
			if !fl_gfold_add(mut g.facc, c, kp, nk, kg, ncol, ci) {
				return false
			}
		} else if p.col_first.len > ci && p.col_first[ci] {
			for t in 0 .. nk {
				x := kg[t] * ncol + ci
				if g.cols[x].len() == 0 {
					i := if isnil(kp) { t } else { unsafe { kp[t] } }
					g.cols[x].push(unsafe { &cv[ci] }, i)
				}
			}
		}
	}
	return true
}

@[inline]
fn fl_gfold_cell(p voidptr, w int, i int) i64 {
	return unsafe {
		match w {
			8 { (&i64(p))[i] }
			4 { i64((&i32(p))[i]) }
			2 { i64((&i16(p))[i]) }
			else { i64((&i8(p))[i]) }
		}
	}
}

// fl_gfold_add adds int column `c`'s kept rows to their groups' accumulators of column ci, each
// prefix checked; false when one leaves the i64.
@[direct_array_access]
fn fl_gfold_add(mut acc []FlIAcc, c &cx.Column, kp &int, nk int, kg []int, ncol int, ci int) bool {
	pv := c.values_ptr()
	w := c.width()
	if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type || isnil(pv)
		|| w !in [1, 2, 4, 8] {
		return false
	}
	for t in 0 .. nk {
		i := if isnil(kp) { t } else { unsafe { kp[t] } }
		v := fl_gfold_cell(pv, w, i)
		x := kg[t] * ncol + ci
		a := acc[x].s
		s := i64(u64(a) + u64(v))
		if (v > 0 && s < a) || (v < 0 && s > a) {
			return false
		}
		acc[x].s = s
		if s > acc[x].hi {
			acc[x].hi = s
		} else if s < acc[x].lo {
			acc[x].lo = s
		}
	}
	return true
}

// fl_gfold_groups merges the ranges' folded int columns into the groups' columns in chunk order —
// each range's least and greatest prefix checked on the sum before it — and counts the fold.
// false: a prefix past the i64 (the caller runs the pass unfolded).
fn fl_gfold_groups(parts []FlPart, gmaps [][]int, p &FlPlan, ncol int, mut g FlGroups) bool {
	gfc, nf := fl_gfold_cols(p, ncol)
	if nf == 0 {
		return true
	}
	for ci in 0 .. ncol {
		if !(p.col_ifold.len > ci && p.col_ifold[ci]) {
			continue
		}
		mut acc := []i64{len: g.nkeys}
		for pi, pt in parts {
			gm := gmaps[pi]
			for lg in 0 .. gm.len {
				x := lg * ncol + ci
				if x >= pt.facc.len {
					continue
				}
				a := pt.facc[x]
				gi := gm[lg]
				checked_add_i64(acc[gi], a.hi) or { return false }
				checked_add_i64(acc[gi], a.lo) or { return false }
				acc[gi] += a.s
			}
		}
		for gi in 0 .. g.nkeys {
			g.cols[gi * ncol + ci] = FlCol{
				has_p:   true
				partial: cx.mk_int(acc[gi])
				nfold:   g.counts[gi]
			}
		}
		// a summed-only column folded on its own int lane, never boxed: it counts where
		// FlCol.fold_typed's int run would have (g_fl_fold_typed, a group a column)
		g_fl_fold_typed += u64(g.nkeys)
	}
	mut held := u64(0)
	mut reuse := u64(0)
	for pt in parts {
		reuse += u64(pt.kreuse)
		for x, c in pt.cols {
			if gfc[x % ncol] {
				held += u64(c.len())
			}
		}
	}
	g_fl_gfold_held = held
	g_fl_gfold_key_reuse += reuse
	g_fl_gfold_runs++
	return true
}

// fl_groups_refold runs the grouped pass again with no int column folded: a fold whose prefix
// left the i64 answers as the unfolded columns do (the walker's [$sum] refusal).
fn fl_groups_refold(l &cx.ShapedRecordList, p &FlPlan, ncol int) ?FlGroups {
	g_fl_gfold_declined++
	p2 := FlPlan{
		...*p
		col_ifold: []bool{len: ncol}
	}
	return fl_groups_of(l, &p2, ncol)
}
