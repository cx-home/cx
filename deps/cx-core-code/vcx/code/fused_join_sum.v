@[has_globals]
module code

import cx
import os

// fused_join_sum.v — a join bound by a [?let] whose every read is [$count $jn] or a [$sum] over one
// field of its records is answered from the probe's matches, with no column gathered
// (cx-core-code#270, the H2O join programs j1q1 .. j1q5; fused_join_sum_test.v).
//
//   [?let [= $jn [?to-array [?for [in $a $x] [in $b $y] [where [= $a.id1 $b.id1]] [yield {…}]]]]
//     ({v1: [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]],
//       v2: [$sum [?to-array [?for [in $r $jn] [= $w [$map:get $r "v2"]] [where [!= $w null]] [yield $w]]]],
//       n: [$count $jn]})]
//
// Since cx-core-code#309 the join gathers only the fields its readers name (fused_join_keep.v);
// here, when every reader is such a [$sum] (FjKeep.sums), the kernel folds each summed field from
// its side's column at the matches, in match order — the walker's row order, so the floats add
// left to right as the walker adds them over the gathered column (sum_column_of) — and answers a
// list of as many records as matches, each without fields (one absent column a chunk, named
// fj_sum_mark: [$count] reads its length). Each [$sum] call then answers its fold (fj_sum_answer,
// at eval_call's head) before anything reads a record — the records hold no field, so a reader
// that read them would add nothing. Hence the route is taken only where every [$sum] reader is
// the interpreter's call: from a positional [?let] of the walker's (eval_let / eval_let_tail set
// g_fj_sum_let for let_value_eval), which drops its folds when its body is done
// (fj_sums_trim); and at a compiled or native comprehension site (fcomp_eval_keep) only when each
// [$sum] reader was compiled as an .fcomp node of its own (FjLet.sites, CCtx.fsums) — whose
// folds stay until fj_sums_max newer ones push them out. A [$sum] that meets such a list
// without its fold refuses.
//
// g_fj_sum_probe counts the joins answered so; g_fj_sum_probe_off (a test's) and
// CX_FUSED_JOIN_SUM=0: the gathered columns, as before.

// FjSum is one [$sum] reader of the join: its comprehension's clauses (its identity) and the
// yielded field it sums.
struct FjSum {
	comp  voidptr
	field string
	// plain: [yield $r.F] (every cell read); else the present shape (absent and null cells skipped)
	plain bool
}

// FjSumSites is the [$sum] calls a compiled tier handed to the interpreter whole (an .fcomp node,
// CCtx.fsums), by their comprehension's clauses.
@[heap]
struct FjSumSites {
mut:
	comps map[voidptr]bool
}

// fj_sum_mark is the one field name of a join answered from its matches: no yield's key (fj_name_key
// takes a name-shaped key), so a [$sum] that finds such a list without its fold refuses
// (fj_sum_answer) rather than add the records' missing fields.
const fj_sum_mark = '\x01fj-sum'

// fj_sums_max: the folds kept at once. The walker's [?let] drops its own (fj_sums_trim); a compiled
// or native site's stay until this many newer ones push them out — a [$sum] over a list whose fold
// was dropped refuses.
const fj_sums_max = 256

// FjSums is a join answered from its matches: the answer list, and each summing comprehension's
// answer.
struct FjSums {
	list  voidptr
	comps []voidptr
	vals  []cx.Node
}

__global g_fj_sum_probe = u64(0)
__global g_fj_sum_probe_off = false
__global g_fj_sums = []FjSums{}
// g_fj_sum_let: set by the walker's positional [?let] just before its value is evaluated
// (let_value_eval reads and clears it)
__global g_fj_sum_let = false
// g_fj_sum_rand_max: the build side's rows over which a sum of its field keeps the gathered
// columns. The fold reads that side at the matches' rows in hash order on one thread, a cache miss
// a row once the side outgrows the cache, where the gather spreads those reads over the workers:
// H2O j5 (J1_big's 1e7 rows) answered in 203 ms folded vs 73 gathered (box-p-pc270g, x5 medians).
// A left side's rows come in probe order and fold at any size. A test lowers it.
__global g_fj_sum_rand_max = int(1048576)

const fj_sum_off = os.getenv('CX_FUSED_JOIN_SUM') == '0'

// fj_sum_read answers the [$sum] reader `n` is of the let's `name` — [$sum C] or
// [$sum [?to-array C]] with C [?for [in $r $name] [yield $r.F]] or
// [?for [in $r $name] [= $w [$map:get $r "F"]] [where [!= $w null]] [yield $w]] — or none.
fn fj_sum_read(n cx.ProgramCall, name string, env &MatchEnv) ?FjSum {
	if n.name != 'sum' || n.args().len != 1 || n.path().len != 0 || n.fallible() || n.must_succeed()
		|| n.arg_labels().any(it != '') || fused_name_rebound('sum', env) {
		return none
	}
	f := sum_column_comp(n.args()[0])?
	if f.path.len != 0 || f.outer_form == .map || f.yield_form != .sequence {
		return none
	}
	if _ := f.yield_value {
		return none
	}
	if f.clauses.len != 1 && f.clauses.len != 3 {
		return none
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' || c0.bind == name || c0.join {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	if _ := c0.expr {
		return none
	}
	src := c0.source or { return none }
	if !fj_plain_read(src, name) {
		return none
	}
	if f.clauses.len == 1 {
		y := f.yield
		if y is cx.ProgramBinding {
			if y.name == c0.bind && y.type_test() == '' && !y.is_rest() && y.path().len == 1
				&& y.path()[0].kind == .member && y.path()[0].predicates.len == 0
				&& y.path()[0].computed_name == '' && y.path()[0].name != '' {
				return FjSum{
					comp:  voidptr(f.clauses.data)
					field: y.path()[0].name
					plain: true
				}
			}
		}
		return none
	}
	// the present shape (fused_present_field's, read before any list exists)
	if isnil(env) || isnil(env.state) {
		return none
	}
	c1 := f.clauses[1]
	if c1.kind != .binding || c1.bind == '' || c1.bind == '_' || c1.bind == c0.bind
		|| c1.bind == name || c1.join {
		return none
	}
	if _ := c1.pattern {
		return none
	}
	gc := sp_call(c1.expr or { return none }, [], 2)?
	if !sp_is_map_get(gc.name, env) || !fp_is_bind(gc.args()[0], c0.bind) {
		return none
	}
	if gc.args()[1] !is cx.ProgramLiteral {
		return none
	}
	kl := gc.args()[1] as cx.ProgramLiteral
	if kl.kind != .string_lit || kl.data_type() != '' || !isnil(kl.x()) || kl.items().len != 0 {
		return none
	}
	c2 := f.clauses[2]
	if c2.kind != .filter || c2.join || c2.bind != '' {
		return none
	}
	if _ := c2.pattern {
		return none
	}
	ne := sf_elem(c2.expr or { return none }, ['!='])?
	if fused_name_rebound('!=', env) {
		return none
	}
	if !((fp_is_bind(ne.items()[0], c1.bind) && fp_is_null(ne.items()[1], env))
		|| (fp_is_null(ne.items()[0], env) && fp_is_bind(ne.items()[1], c1.bind))) {
		return none
	}
	if !fp_is_bind(f.yield, c1.bind) {
		return none
	}
	return FjSum{
		comp:  voidptr(f.clauses.data)
		field: kl.str_val()
	}
}

// fj_sum_route answers the join whose clauses are `comp` from its matches `mm` when the hint
// marks every reader a [$sum] of one yielded field (FjKeep.sums): each field folded from its
// side's column (fj_sum_fold), the folds kept (g_fj_sums), and a list of mm.n records without
// fields; none — the gathered columns — when a field does not fold.
fn fj_sum_route(la &cx.ShapedRecordList, lb &cx.ShapedRecordList, outs []FjOut, mm FjMatches, comp voidptr) ?&cx.ShapedRecordList {
	k := g_fj_keep
	if fj_sum_off || g_fj_sum_probe_off || fj_keep_off || g_fj_keep_test_off || isnil(k)
		|| k.comp != comp || k.sums.len == 0 || mm.n == 0 || outs.len == 0 {
		return none
	}
	// the serial fold runs on this thread: at more than one worker the gather (on the workers)
	// and sum_column_blocks_par answer sooner (box-p-pc270h: j2 23.9 folded vs 21.5 gathered, j4
	// 23.4 vs 21.7 ms); at one worker it wins 15-33 % (x86-pc270w)
	if fused_workers(la.chunks.len) > 1 {
		return none
	}
	// a field summed by both shapes folds once a shape
	mut done := map[string]cx.Node{}
	mut comps := []voidptr{cap: k.sums.len}
	mut vals := []cx.Node{cap: k.sums.len}
	for s in k.sums {
		key := '${s.plain} ${s.field}'
		if key !in done {
			mut oi := -1
			for i, o in outs {
				if o.name == s.field {
					oi = i
					break
				}
			}
			if oi < 0 {
				return none
			}
			o := outs[oi]
			if o.side != 0 && lb.len() > g_fj_sum_rand_max {
				return none
			}
			side := if o.side == 0 { la } else { lb }
			done[key] = fj_sum_fold(side, o.field, o.side, mm, s.plain)?
		}
		comps << s.comp
		vals << done[key] or { return none }
	}
	return fj_sum_answer_list(mm.n, comps, vals)
}

// fj_sum_answer_list is a summed join's answer: n records, none with a field ([$count] reads its
// length), its sums kept for its readers (g_fj_sums: each comprehension's clauses and its sum).
fn fj_sum_answer_list(n int, comps []voidptr, vals []cx.Node) ?&cx.ShapedRecordList {
	mut chunks := []&cx.Chunk{cap: n / cx.chunk_rows_max + 1}
	mut lo := 0
	for lo < n {
		hi := if lo + cx.chunk_rows_max < n { lo + cx.chunk_rows_max } else { n }
		chunks << cx.chunk_over([fj_sum_mark], [cx.column_absent(hi - lo)], hi - lo)?
		lo = hi
	}
	l := cx.list_of_chunks(chunks)
	if g_fj_sums.len >= fj_sums_max {
		g_fj_sums.delete(0)
	}
	g_fj_sums << FjSums{
		list:  voidptr(l)
		comps: comps
		vals:  vals
	}
	g_fj_sum_probe++
	return l
}

// fj_sum_probe_route answers the join whose clauses are `comp` from the probe when the hint's
// every reader is a [$count] or a [$sum] of one field (FjKeep.sums), each summed field a float
// column of its side with every cell present and valid (the plain and the present shape then sum
// the same cells), at most fj_sums_fields_max of them, and fj_probe_sums takes the join (a direct
// table of unique integer keys): no match pairs, no column; none — the matches are made.
// `left` (a [$join … type: :left], sj_sum_probe): the answer is every left row — the matches, then
// the rows with none, their right fields absent — so a right field's sum must be the present
// shape's (the absent cells skipped: the matches' cells alone).
fn fj_sum_probe_route(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int, outs []FjOut, comp voidptr, left bool) ?&cx.ShapedRecordList {
	k := g_fj_keep
	if fj_sum_off || g_fj_sum_probe_off || fj_keep_off || g_fj_keep_test_off || isnil(k)
		|| k.comp != comp || k.sums.len == 0 || outs.len == 0 || (kind != 1 && kind != 2) {
		return none
	}
	mut pouts := []FjOut{cap: fj_sums_fields_max}
	mut at := []int{cap: k.sums.len}
	for s in k.sums {
		mut oi := -1
		for i, o in outs {
			if o.name == s.field {
				oi = i
				break
			}
		}
		if oi < 0 {
			return none
		}
		o := outs[oi]
		// the build side's field is read at the matches' rows in hash order (fj_sum_route's bound)
		if o.side != 0 && lb.len() > g_fj_sum_rand_max {
			return none
		}
		if left && o.side != 0 && s.plain {
			return none
		}
		l := if o.side == 0 { la } else { lb }
		for ch in l.chunks {
			if !ch.is_records() || o.field >= ch.col_count() {
				return none
			}
			c := ch.col(o.field)
			if c.kind() != .float64 || c.scalar_type() != .float_type || c.absent_count() != 0
				|| !c.all_valid() {
				return none
			}
		}
		mut pi := -1
		for i, p in pouts {
			if p.name == o.name {
				pi = i
				break
			}
		}
		if pi < 0 {
			if pouts.len == fj_sums_fields_max {
				return none
			}
			pi = pouts.len
			pouts << o
		}
		at << pi
	}
	ps := fj_probe_sums_of(la, fa, lb, fb, kind, pouts, left)?
	if ps.n == 0 {
		return none
	}
	mut comps := []voidptr{cap: k.sums.len}
	mut vals := []cx.Node{cap: k.sums.len}
	for i, s in k.sums {
		comps << s.comp
		vals << cx.mk_float(ps.sums[at[i]])
	}
	return fj_sum_answer_list(ps.n, comps, vals)
}

// sj_sum_probe answers a [$join A B {on: F, type: :inner or :left, as: :records}] whose keep
// hint (kc, sj_keep_arm) carries sums from the probe (fj_sum_probe_route): both sides shaped
// record lists keyed on one integer field F, the answer's fields named as sj_records_gathered
// names them. None — the hash kernel and the gathered columns then run — for anything else.
fn sj_sum_probe(a cx.Node, b cx.Node, field string, left bool, rkeys []string, suffix string, kc voidptr) ?&cx.ShapedRecordList {
	if fused_off || g_fused_force_off {
		return none
	}
	la := a.shaped_record_list() or { return none }
	lb := b.shaped_record_list() or { return none }
	if la.flags != 0 || lb.flags != 0 {
		return none
	}
	ka := fj_keys(la) or { return none }
	kb := fj_keys(lb) or { return none }
	fa := ka.index(field)
	fb := kb.index(field)
	if fa < 0 || fb < 0 {
		return none
	}
	kind := fj_key_kind(la, fa)
	if kind != 1 || fj_key_kind(lb, fb) != kind {
		return none
	}
	mut outs := []FjOut{cap: ka.len + kb.len}
	for i, k in ka {
		outs << FjOut{
			name:  k
			side:  0
			field: i
		}
	}
	for j, k in kb {
		if k in rkeys {
			continue
		}
		outs << FjOut{
			name:  if k in ka { k + suffix } else { k }
			side:  1
			field: j
		}
	}
	mut seen := map[string]bool{}
	for o in outs {
		if o.name in seen {
			return none
		}
		seen[o.name] = true
	}
	l := fj_sum_probe_route(la, fa, lb, fb, kind, outs, kc, left)?
	g_fused_runs++
	return l
}

// fj_sum_fold is the left fold of field `j` of list `l` (the join's side `side`) at the matches
// in match order — what sum_column_of answers over the gathered column: ints in a checked i64,
// floats in the f64 the walker adds them in. The plain shape (a one-clause comprehension) needs
// every cell present and valid; the present shape skips the absent and null ones and needs one.
// None for any other column kind (a decimal, a text), kinds that differ across chunks, or an int
// sum that overflows.
@[direct_array_access]
fn fj_sum_fold(l &cx.ShapedRecordList, j int, side int, mm FjMatches, plain bool) ?cx.Node {
	if l.chunks.len == 0 {
		return none
	}
	present := !plain
	mut k0 := cx.ColKind.null_col
	for ch in l.chunks {
		if !ch.is_records() || j >= ch.col_count() {
			return none
		}
		col := ch.col(j)
		k := col.kind()
		if k == .null_col {
			if !present {
				return none
			}
			continue
		}
		st := col.scalar_type()
		if !((k == .integer && st == .int_type) || (k == .float64 && st == .float_type)) {
			return none
		}
		if k0 != .null_col && k != k0 {
			return none
		}
		k0 = k
		if !present && (col.absent_count() != 0 || !col.all_valid()) {
			return none
		}
	}
	if k0 == .null_col {
		return none
	}
	mut acc := i64(0)
	// RULING SUM-270 (a): the floats add in fixed blocks of 65,536 by their index among the summed
	// cells (sum_blocks.v), as sum_column_of adds the gathered column's
	mut ft := 0.0 // the finished blocks' sums, in order
	mut fb := 0.0 // the block's sum, from 0.0
	mut n := 0
	mut c_lo := l.starts[0]
	mut c_hi := l.starts[1]
	mut col := l.chunks[0].col(j)
	mut every := col.kind() != .null_col && col.all_valid() && col.absent_count() == 0
	// the chunk of a row through the gather's table (indexed_cursor): a lookup, not a search
	mut cur := l.indexed_cursor(mm.n)
	for pt in mm.parts {
		rows := if side == 0 { pt.ma } else { pt.mb }
		for r in rows {
			if r < c_lo || r >= c_hi {
				ch, i0 := cur.at(r)
				c_lo = r - i0
				col = ch.col(j)
				c_hi = c_lo + col.len()
				every = col.kind() != .null_col && col.all_valid() && col.absent_count() == 0
			}
			i := r - c_lo
			if !every {
				if col.kind() == .null_col || !(col.present_at(i) && col.valid_at(i)) {
					continue
				}
			}
			if k0 == .float64 {
				fb += col.float_value(i)
				n++
				if n % sum_block_rows == 0 {
					ft += fb
					fb = 0.0
				}
			} else {
				acc = checked_add_i64(acc, col.int_value(i))?
				n++
			}
		}
	}
	if n == 0 {
		return none
	}
	return if k0 == .float64 { cx.mk_float(ft + fb) } else { cx.mk_int(acc) }
}

// fj_sum_answer answers eval_call's [$sum C] when C is a summing comprehension a join answered
// from its matches over that join's list (g_fj_sums): 1 and the fold; 2 when the list is such an
// answer (fj_sum_mark) whose fold for C is not kept — the call refuses rather than add records
// that hold no field; 0 otherwise (the call as always).
fn fj_sum_answer(c &cx.ProgramCall, mut env MatchEnv) (cx.Node, int) {
	if c.args().len != 1 || c.path().len != 0 || c.must_succeed() || c.fallible() {
		return cx.mk_null(), 0
	}
	f := sum_column_comp(c.args()[0]) or { return cx.mk_null(), 0 }
	if f.clauses.len == 0 {
		return cx.mk_null(), 0
	}
	l := fp_source_list(&f, mut env) or { return cx.mk_null(), 0 }
	lp := voidptr(l)
	cp := voidptr(f.clauses.data)
	for e := g_fj_sums.len - 1; e >= 0; e-- {
		if g_fj_sums[e].list != lp {
			continue
		}
		for i, ec in g_fj_sums[e].comps {
			if ec == cp {
				g_fused_runs++
				return g_fj_sums[e].vals[i], 1
			}
		}
	}
	if l.chunks.len > 0 && l.chunks[0].is_records() && l.chunks[0].col_count() == 1
		&& l.chunks[0].keys()[0].key_value.string_value() == fj_sum_mark {
		return cx.mk_null(), 2
	}
	return cx.mk_null(), 0
}

// fj_sums_trim drops the folds kept since `mark` (a [?let] whose body is done: nothing reads its
// names after it).
@[inline]
fn fj_sums_trim(mark int) {
	if g_fj_sums.len > mark {
		g_fj_sums.trim(mark)
	}
}
