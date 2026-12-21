module code

import cx

// fused_project.v — a field's column read out of a shaped record list (cx-core-data#83 row 1;
// cx-core-data:spec/02-working/columnar.md §4.2, §5.2).
//
// A comprehension whose one clause walks a shaped record list and whose yield is one field of
// the record,
//
//   [?for [in $r $x] [yield $r.a]]
//
// answers the field's cells in row order, read from each chunk's column with no frame, no record
// and no binding per row: the cells the walker's `$r.a` reads (cx.Column.cell, the record's own
// read). A column of int, float or decimal cells with every cell present and none null is read
// so; anything else — another clause, another yield, a list of items, a text or nested column, a
// null or absent cell — leaves the comprehension to the walker before anything is read.

// fused_project_field answers the column index `f` yields of `l`'s records, or -1.
fn fused_project_field(f cx.ProgramForComp, l &cx.ShapedRecordList) int {
	if f.clauses.len != 1 || f.outer_form == .map || f.yield_form != .sequence {
		return -1
	}
	if _ := f.yield_value {
		return -1
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' {
		return -1
	}
	if _ := c0.pattern {
		return -1
	}
	if _ := c0.expr {
		return -1
	}
	if l.chunks.len == 0 || !l.chunks[0].is_records() {
		return -1
	}
	keys := l.chunks[0].keys().map(it.key_value.string_value())
	j := fl_field_of(f.yield, c0.bind, keys)
	if j < 0 {
		return -1
	}
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return -1
		}
		ks := ch.keys()
		if ks[j].key_value.string_value() != keys[j] {
			return -1
		}
		c := ch.col(j)
		if c.absent_count() != 0 || !c.all_valid() {
			return -1
		}
		k := c.kind()
		st := c.scalar_type()
		if !((k == .integer && st == .int_type)
			|| (k == .float64 && st == .float_type)
			|| (k == .decimal128 && st == .decimal_type)) {
			return -1
		}
	}
	return j
}

// for_comp_fused_project_field answers the column index eval_for_comp_fused_project reads `f`'s
// yield from: `f` is one generator over a plain binding to a shaped record list and its yield one
// field of the record (fused_project_field); -1 — the walker runs it. It reads the binding and the
// list's columns, nothing else.
@[noinline]
fn for_comp_fused_project_field(f &cx.ProgramForComp, mut env MatchEnv) int {
	if fused_off || g_fused_force_off || f.path.len > 0 || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) || f.clauses.len != 1 {
		return -1
	}
	src := f.clauses[0].source or { return -1 }
	if src !is cx.ProgramBinding {
		return -1
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return -1
	}
	sv := env.bind_get(sb.name) or { return -1 }
	l := sv.shaped_record_list() or { return -1 }
	return fused_project_field(*f, l)
}

// eval_for_comp_fused_project answers eval_for_comp's value of `f` read as its yield's column, for
// an `f` for_comp_fused_project_field has just taken (the same binding and columns read again:
// nothing ran between).
//
// Its own frame, reached from eval_for_comp_body by a bare return: eval_for_comp_body is a frame
// of every level of a recursion through a comprehension, and the wasm build compiles the
// evaluator at -O0 (every local of every branch takes stack) against a fixed linear-stack budget
// (cx_stack_guard.c; code.md §7.7) — this path's locals inside it grew its frame by 256 B and the
// playground's diagram emitter refused at call depth 18.
@[noinline]
fn eval_for_comp_fused_project(f &cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !cx.Node {
	j := for_comp_fused_project_field(f, mut env)
	if j < 0 {
		return error('fused project: the comprehension is not one field of a shaped record list')
	}
	sb := (f.clauses[0].source or { return error('fused project: no source') }) as cx.ProgramBinding
	sv := env.bind_get(sb.name) or { return error('fused project: ${sb.name} unbound') }
	l := sv.shaped_record_list() or { return error('fused project: not a shaped record list') }
	mut items := []cx.Node{cap: l.len()}
	for ch in l.chunks {
		c := ch.col(j)
		for i in 0 .. ch.rows {
			items << c.cell(i)
		}
	}
	pr.fused = true
	pr.set(0, 'kernel', 'scan')
	pr.set(1, 'kernel', 'field')
	pr.columns = [l.chunks[0].keys()[j].key_value.string_value()]
	g_fused_runs++
	return for_comp_shape(*f, items)!
}

// ── the present cells of a field (cx-core-code#269: every H2O join query's second pass) ────────
//
//   [?for [in $r $jn] [= $w [$m:get $r "v2"]] [where [!= $w null]] [yield $w]]
//
// over a shaped record list answers what the walker answers — the cells of column v2 in row order
// whose record has the key and whose value is not null: [$m:get] (cx-stdlib/map through its import
// alias, not rebound) of a record without the key answers absent, and [!= absent null] is false as
// [!= null null] is — read from each chunk's column and its presence and validity bitmaps with no
// frame, no record and no binding per row. A :left join's unmatched rows hold no right-side field
// (records-text-left in fused_differential_test.v), so this is the pass that reads them. The
// column's cells are int, float or decimal (fused_project_field's kinds); anything else — another
// clause, a [where] of another comparand, a yield of another binding, a rebound `!=` or `null`, a
// key that is no quoted string or names no field, a text or nested column — leaves the
// comprehension to the walker before anything is read.

// fp_is_null reports whether `n` is the bare `null` (the parser's zero-argument null call), not
// rebound.
fn fp_is_null(n cx.ProgramNode, env &MatchEnv) bool {
	if n !is cx.ProgramCall {
		return false
	}
	c := n as cx.ProgramCall
	return c.name == 'null' && !c.explicit_call() && c.args().len == 0 && c.path().len == 0
		&& !c.fallible() && !c.must_succeed() && 'null' !in env.closures && !env.bind_has('null')
}

// fp_is_bind reports whether `n` is the plain binding `name` (no step, no type test, no rest).
fn fp_is_bind(n cx.ProgramNode, name string) bool {
	if n !is cx.ProgramBinding {
		return false
	}
	b := n as cx.ProgramBinding
	return b.name == name && b.path().len == 0 && b.type_test() == '' && !b.is_rest()
}

// fused_present_field answers the column index of the field whose present, not-null cells `f`
// yields of `l`'s records, or -1.
fn fused_present_field(f cx.ProgramForComp, l &cx.ShapedRecordList, env &MatchEnv) int {
	if isnil(env) || isnil(env.state) || f.clauses.len != 3 || f.outer_form == .map
		|| f.yield_form != .sequence {
		return -1
	}
	if _ := f.yield_value {
		return -1
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' || c0.join {
		return -1
	}
	if _ := c0.pattern {
		return -1
	}
	if _ := c0.expr {
		return -1
	}
	c1 := f.clauses[1]
	if c1.kind != .binding || c1.bind == '' || c1.bind == '_' || c1.bind == c0.bind || c1.join {
		return -1
	}
	if _ := c1.pattern {
		return -1
	}
	gc := sp_call(c1.expr or { return -1 }, [], 2) or { return -1 }
	if !sp_is_map_get(gc.name, env) || !fp_is_bind(gc.args()[0], c0.bind) {
		return -1
	}
	if gc.args()[1] !is cx.ProgramLiteral {
		return -1
	}
	kl := gc.args()[1] as cx.ProgramLiteral
	if kl.kind != .string_lit || kl.data_type() != '' {
		return -1
	}
	c2 := f.clauses[2]
	if c2.kind != .filter || c2.join {
		return -1
	}
	ne := sf_elem(c2.expr or { return -1 }, ['!=']) or { return -1 }
	if fused_name_rebound('!=', env) {
		return -1
	}
	if !((fp_is_bind(ne.items()[0], c1.bind) && fp_is_null(ne.items()[1], env))
		|| (fp_is_null(ne.items()[0], env) && fp_is_bind(ne.items()[1], c1.bind))) {
		return -1
	}
	if !fp_is_bind(f.yield, c1.bind) {
		return -1
	}
	if l.chunks.len == 0 || !l.chunks[0].is_records() {
		return -1
	}
	keys := l.chunks[0].keys().map(it.key_value.string_value())
	j := keys.index(kl.str_val())
	if j < 0 {
		return -1
	}
	// a chunk whose column holds no present, valid cell (a :left join's unmatched rows: a null
	// column, every cell absent) adds none; the others are one numeric kind
	mut numeric := false
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return -1
		}
		if ch.keys()[j].key_value.string_value() != keys[j] {
			return -1
		}
		c := ch.col(j)
		k := c.kind()
		if k == .null_col {
			continue
		}
		st := c.scalar_type()
		if !((k == .integer && st == .int_type) || (k == .float64 && st == .float_type)
			|| (k == .decimal128 && st == .decimal_type)) {
			return -1
		}
		numeric = true
	}
	return if numeric { j } else { -1 }
}

// for_comp_fused_present_field answers the column eval_for_comp_fused_present reads `f`'s cells
// from (fused_present_field over the list a plain binding holds), or -1 — the walker runs it.
@[noinline]
fn for_comp_fused_present_field(f &cx.ProgramForComp, mut env MatchEnv) int {
	if fused_off || g_fused_force_off || f.path.len > 0 || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) || f.clauses.len != 3 {
		return -1
	}
	l := fp_source_list(f, mut env) or { return -1 }
	return fused_present_field(*f, l, &env)
}

// fp_source_list answers the shaped record list the first clause of `f` walks through a plain
// binding, or none.
fn fp_source_list(f &cx.ProgramForComp, mut env MatchEnv) ?&cx.ShapedRecordList {
	src := f.clauses[0].source or { return none }
	if src !is cx.ProgramBinding {
		return none
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return none
	}
	sv := env.bind_get(sb.name) or { return none }
	return sv.shaped_record_list()
}

// eval_for_comp_fused_present answers eval_for_comp's value of `f` for an `f`
// for_comp_fused_present_field has just taken: the present, valid cells of its column in row
// order. Its own frame, reached by a bare return (eval_for_comp_fused_project's note).
@[noinline]
fn eval_for_comp_fused_present(f &cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !cx.Node {
	j := for_comp_fused_present_field(f, mut env)
	if j < 0 {
		return error('fused present: the comprehension is not the present cells of a shaped record list field')
	}
	l := fp_source_list(f, mut env) or { return error('fused present: not a shaped record list') }
	mut items := []cx.Node{cap: l.len()}
	for ch in l.chunks {
		c := ch.col(j)
		if c.kind() == .null_col {
			continue
		}
		if c.all_valid() {
			for i in 0 .. ch.rows {
				items << c.cell(i)
			}
			continue
		}
		for i in 0 .. ch.rows {
			if c.present_at(i) && c.valid_at(i) {
				items << c.cell(i)
			}
		}
	}
	pr.fused = true
	pr.set(0, 'kernel', 'scan')
	pr.set(1, 'kernel', 'present')
	pr.set(2, 'kernel', 'present')
	pr.columns = [l.chunks[0].keys()[j].key_value.string_value()]
	g_fused_runs++
	return for_comp_shape(*f, items)!
}

// ── [$sum] over a field's column (cx-core-data#83 row 1) ─────────────────────────────────────
//
// `[$sum [?for [in $r $x] [yield $r.a]]]` over a shaped record list whose column `a` is int,
// float or decimal (fused_project_field) is the walker's left fold over the column's cells in
// row order (eval.v's 'sum'), computed on the column with no cell built: ints in a checked i64,
// floats in the f64 the walker adds them in, decimals of one scale as the exact sum of their
// mantissas at that scale — the fixed point the walker's fold answers while every prefix fits it
// (cx_exact_fix_add), here held to ±(2^63 − 1). A column whose chunks disagree in kind or scale,
// an int prefix that overflows, or a decimal prefix past the i64 leaves the call its own path
// (eval_sum_column_own), the comprehension then evaluated and summed as always.

// sum_column_fuses reports whether eval_call's call `c` is `[$sum C]` with C such a comprehension
// written in place and `sum` the builtin. It reads no value but the list's columns.
fn sum_column_fuses(c &cx.ProgramCall, mut env MatchEnv) bool {
	if c.name != 'sum' || c.args().len != 1 || c.path().len != 0 || c.must_succeed()
		|| c.arg_labels().any(it != '') || fused_name_rebound('sum', &env) || fused_off
		|| g_fused_force_off || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return false
	}
	f := sum_column_comp(c.args()[0]) or { return false }
	if f.path.len != 0 || (f.clauses.len != 1 && f.clauses.len != 3) {
		return false
	}
	l := fp_source_list(&f, mut env) or { return false }
	if l.len() == 0 {
		return false
	}
	return if f.clauses.len == 1 {
		fused_project_field(f, l) >= 0
	} else {
		fused_present_field(f, l, &env) >= 0
	}
}

// sum_column_comp answers the comprehension a [$sum] argument is — written in place, or the one
// positional source of a [?to-array] written in place (the same items, an array of them: the
// fold reads them in the same order) — or none.
fn sum_column_comp(a cx.ProgramNode) ?cx.ProgramForComp {
	if a is cx.ProgramForComp {
		return a as cx.ProgramForComp
	}
	if a !is cx.ProgramDirective {
		return none
	}
	d := a as cx.ProgramDirective
	if d.name != 'to-array' || d.path().len != 0 || d.slots().len != 1 || d.slots()[0].label != ''
		|| d.slots()[0].kind != .positional || d.slots()[0].value !is cx.ProgramForComp {
		return none
	}
	return d.slots()[0].value as cx.ProgramForComp
}

// eval_sum_column answers a call sum_column_fuses takes. Its own frame, reached by a bare return
// (eval_join_find_all_text's note: eval_call's frame is the wasm build's recursion depth).
@[noinline]
fn eval_sum_column(c &cx.ProgramCall, mut env MatchEnv) !cx.Node {
	f := sum_column_comp(c.args()[0]) or { return eval_sum_column_own(c, mut env) }
	l := fp_source_list(&f, mut env) or { return eval_sum_column_own(c, mut env) }
	present := f.clauses.len == 3
	j := if present { fused_present_field(f, l, &env) } else { fused_project_field(f, l) }
	if j < 0 {
		return eval_sum_column_own(c, mut env)
	}
	r := sum_column_of(l, j, present) or { return eval_sum_column_own(c, mut env) }
	// the comprehension's plan record (columnar.md §5.8): a scan and its field's column
	source, srcv := plan_source_of(f, mut env)
	if source != '' {
		mut pr := plan_run_begin(&cx.ProgramForComp{
			...f
		}, source, srcv)
		pr.fused = true
		pr.set(0, 'kernel', 'scan')
		pr.set(1, 'kernel', if present { 'present' } else { 'field' })
		if present {
			pr.set(2, 'kernel', 'present')
		}
		pr.columns = [l.chunks[0].keys()[j].key_value.string_value()]
		plan_record(mut pr, cx.mk_null())
	}
	g_fused_runs++
	return r
}

// sum_column_of is the left fold of column j's cells — with `present`, of its present, not-null
// cells only (fused_present_field), none when there is no such cell — or none (the call's own
// path answers).
@[direct_array_access]
fn sum_column_of(l &cx.ShapedRecordList, j int, present bool) ?cx.Node {
	mut c0 := 0
	for present && c0 < l.chunks.len - 1 && l.chunks[c0].col(j).kind() == .null_col {
		c0++
	}
	k0 := l.chunks[c0].col(j).kind()
	scale := if k0 == .decimal128 { l.chunks[c0].col(j).decimal_scale() } else { i32(0) }
	if k0 == .decimal128 && (scale < 0 || scale > 18) {
		return none
	}
	if k0 == .float64 {
		if fs := sum_column_blocks_par(l, j) {
			return cx.mk_float(fs)
		}
	}
	mut acc := i64(0)
	// RULING SUM-270 (a): the floats add in fixed blocks of 65,536 by their index among the summed
	// cells (sum_blocks.v), as the walker's [$sum] adds them
	mut ft := 0.0 // the finished blocks' sums, in order
	mut fb := 0.0 // the block's sum, from 0.0
	mut n := 0
	for ch in l.chunks {
		col := ch.col(j)
		if present && col.kind() == .null_col {
			continue
		}
		if col.kind() != k0 || (k0 == .decimal128 && col.decimal_scale() != scale) {
			return none
		}
		if !present && !col.all_valid() {
			return none
		}
		every := col.all_valid()
		match k0 {
			.integer {
				for i in 0 .. ch.rows {
					if !every && !(col.present_at(i) && col.valid_at(i)) {
						continue
					}
					acc = checked_add_i64(acc, col.int_value(i))?
					n++
				}
			}
			.float64 {
				pv := unsafe { &f64(col.values_ptr()) }
				if every && !isnil(pv) {
					// a block's run at a time, its sum in a local (no call or store a cell)
					mut i := 0
					for i < ch.rows {
						left := sum_block_rows - n % sum_block_rows
						m := if ch.rows - i < left { ch.rows - i } else { left }
						mut b := fb
						for y in i .. i + m {
							b += unsafe { pv[y] }
						}
						fb = b
						n += m
						i += m
						if n % sum_block_rows == 0 {
							ft += fb
							fb = 0.0
						}
					}
				} else {
					for i in 0 .. ch.rows {
						if !every && !(col.present_at(i) && col.valid_at(i)) {
							continue
						}
						fb += col.float_value(i)
						n++
						if n % sum_block_rows == 0 {
							ft += fb
							fb = 0.0
						}
					}
				}
			}
			else {
				w := unsafe { &u64(col.values_ptr()) }
				for i in 0 .. ch.rows {
					if !every && !(col.present_at(i) && col.valid_at(i)) {
						continue
					}
					n++
					lo := unsafe { w[2 * i] }
					hi := unsafe { w[2 * i + 1] }
					if !((hi == 0 && lo >> 63 == 0) || (hi == ~u64(0) && lo >> 63 == 1
						&& lo != u64(1) << 63)) {
						return none
					}
					acc = checked_add_i64(acc, i64(lo))?
				}
			}
		}
	}
	if n == 0 {
		return none
	}
	return match k0 {
		.integer { cx.mk_int(acc) }
		.float64 { cx.mk_float(ft + fb) }
		else { fl_dec_node(acc, scale) }
	}
}

// sum_column_blocks_par answers float column `j`'s sum when each chunk of `l` but the last holds
// exactly one block (65,536 rows, as a join's gathered chunks and a CSV load's do) and every cell is
// a float: RULING SUM-270 (a)'s blocks are then the chunks, so each chunk is added on a worker from
// 0.0 left to right and the chunks' sums are added in order on this thread — sum_column_of's answer
// bit for bit (H2O j1 / j2 / j4: ~9e6 matches, a serial ~7-8 ms on box-p as one chain, box-p-pc270k).
// none: one chunk, a short chunk before the last, a chunk of another kind or with a null cell, one
// worker, or the switch off.
fn sum_column_blocks_par(l &cx.ShapedRecordList, j int) ?f64 {
	nch := l.chunks.len
	if sum_blocks_par_off || nch < 2 {
		return none
	}
	for k, ch in l.chunks {
		if (k < nch - 1 && ch.rows != sum_block_rows) || ch.rows == 0 {
			return none
		}
		col := ch.col(j)
		if col.kind() != .float64 || !col.all_valid() || isnil(col.values_ptr()) {
			return none
		}
	}
	t := fused_workers(nch)
	if t < 2 {
		return none
	}
	mut sums := []f64{len: nch}
	ps := unsafe { &f64(sums.data) }
	fw_run(t, fn [l, j, nch, t, ps] (w int) {
		for k := w; k < nch; k += t {
			ch := l.chunks[k]
			pv := unsafe { &f64(ch.col(j).values_ptr()) }
			mut b := 0.0
			for i in 0 .. ch.rows {
				b += unsafe { pv[i] }
			}
			unsafe {
				ps[k] = b
			}
		}
	})
	mut total := 0.0
	for b in sums {
		total += b
	}
	g_sum_blocks_par++
	return total
}

// eval_sum_column_own is the call's own path — eval_call's, over its one argument: the
// comprehension evaluated as eval_call evaluates an argument, then the dispatch (`sum` is the
// builtin: no special head, no `$builtin:` escape, no `!`; a comprehension's answer is not an err).
fn eval_sum_column_own(c &cx.ProgramCall, mut env MatchEnv) !cx.Node {
	args := [eval_call_arg(c.args()[0], mut env)!]
	if args[0].is_element() && is_err_value(args[0]) && !call_arg_binds_err_param(*c, 0, env) {
		return call_err_arg_answer(*c, args, args[0], mut env)
	}
	return eval_call_dispatch(*c, args, mut env)
}
