module code

import cx

// fused_bind_sum.v — a [$sum] of a selection whose bindings name a field or a lookup and whose
// later [where]s read them (cx-core-code#272: TPC-H q19's revenue as the colbars kit writes it).
//
//   [$sum [?for [in $l $li] [where [or [= $l.l_shipmode "AIR"] [= $l.l_shipmode "AIR REG"]]]
//               [where [$present [$map:get $band $l.l_partkey]]]
//               [= $b [$map:get $band $l.l_partkey]] [= $q $l.l_quantity]
//               [where [or [and [= $b "Brand#12"] [>= $q 1] [<= $q 11]] …]]
//               [yield [* $l.l_extendedprice [- 1 $l.l_discount]]]]]
//
// Each binding [= $N E] — E a field of the records ($l.F) or [$map:get $M $l.K] of a map bound in
// the comprehension's env by a field — is read where the later [where]s and the yield name $N
// (sb_inline): both read nothing but the row and fail on none, so the binding's one read per row
// and a read per use answer the same. The rewritten [where]s are the selection's (sf_where_preds
// with sf_select_ops: comparisons, trees, probes, [or]s of conjunctions, a lookup compared with a
// number or a quoted string), the kept rows found on the columns (fs_kept_rows), their read fields
// read row by row, and the yield a kernel term (fl_term_of: an int or float field, an int or float
// literal, + - * of those) whose float values add from 0.0 left to right in row order — the walker's fold
// of the comprehension's items. Anything else answers none before anything is evaluated: a binding
// of another expression, one read through a path or as a call, a clause other than a [where] or a
// binding, a yield that is no float, a row the kernels cannot decide (the chunk bails), and the
// [$sum] takes its own path (eval_sum_column_own).

// SsPlan is a [$sum] of a selection: its [where]s, the yield's term and the fields it reads (`outs`).
struct SsPlan {
	sf   SfPlan
	y    FlExpr
	outs []FjOut
}

// sb_inline answers `f` with each binding clause dropped and every later bare read of its name in
// the [where]s and the yield replaced by its expression, or none: no binding, a clause other than a
// [where] or a binding, a binding whose expression is no field of `bind`'s records and no lookup
// (sb_lookup_ok), a name read through a path, a node sb_subst does not read.
fn sb_inline(f cx.ProgramForComp, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv, sel bool) ?cx.ProgramForComp {
	mut names := []string{}
	mut vals := []cx.ProgramNode{}
	mut out := []cx.ProgramForClause{cap: f.clauses.len}
	out << f.clauses[0]
	// a binding that steps a lookup's result may refuse (a member an absent value does not hold),
	// so no [where] — which may drop a row the walker bound it for — follows one
	mut fallible := false
	for c in f.clauses[1..] {
		if _ := c.pattern {
			return none
		}
		if sel && c.kind == .order_by {
			// cx-core-code#272 (q02): a selection's [order-by] keys read the bindings
			mut oks := []cx.ProgramOrderKey{cap: c.order_keys.len}
			for k in c.order_keys {
				oks << cx.ProgramOrderKey{
					...k
					expr: sb_subst(k.expr, names, vals)?
				}
			}
			out << cx.ProgramForClause{
				...c
				order_keys: oks
			}
			continue
		}
		e0 := c.expr or { return none }
		if c.kind == .binding {
			if c.bind == '' || c.bind == '_' || c.bind == bind || c.bind in names {
				return none
			}
			e := sb_subst(e0, names, vals)?
			if fl_field_of(e, bind, keys) < 0 && !sb_lookup_ok(e, bind, keys, l, env) {
				return none
			}
			fallible = fallible || sb_steps_a_call(e)
			names << c.bind
			vals << e
			continue
		}
		if (c.kind != .filter && !(sel && c.kind == .limit)) || c.having || c.join || c.join_on
			|| (c.kind == .filter && fallible) {
			return none
		}
		out << cx.ProgramForClause{
			...c
			expr: sb_subst(e0, names, vals)?
		}
	}
	if names.len == 0 {
		return none
	}
	return cx.ProgramForComp{
		...f
		clauses: out
		yield:   sb_subst(f.yield, names, vals)?
	}
}

// sb_steps_a_call reports whether lookup `e` (sb_lookup_ok) or its key steps a call's result.
fn sb_steps_a_call(e cx.ProgramNode) bool {
	if e !is cx.ProgramCall {
		return false
	}
	c := e as cx.ProgramCall
	return c.path().len > 0 || (c.args().len == 2 && sb_steps_a_call(c.args()[1]))
}

// sb_lookup_ok reports whether `e` is [$map:get $M K] of a map M bound in `env` (not the
// records' name) by K a field of `bind`'s records or (cx-core-code#272, q02's [$map:get $nat
// $s.s_nationkey] of a bound supplier) such a lookup, either stepped to a member (.F) — a read of
// the row; a step may refuse (sb_steps_a_call).
fn sb_lookup_ok(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) bool {
	if isnil(env) {
		return false
	}
	gc, _ := fl_get_call(e) or { return false }
	if !sp_is_map_get(gc.name, env) || gc.args()[0] !is cx.ProgramBinding {
		return false
	}
	mb := gc.args()[0] as cx.ProgramBinding
	if mb.name == bind || mb.path().len > 0 || mb.type_test() != '' || mb.is_rest() {
		return false
	}
	mv := env.bind_get(mb.name) or { return false }
	if !mv.is_map_node() {
		return false
	}
	return fl_field_of(gc.args()[1], bind, keys) >= 0
		|| (gc.args()[1] is cx.ProgramCall && sb_lookup_ok(gc.args()[1], bind, keys, l, env))
}

// sb_subst answers `n` with every bare binding named in `names` replaced by its `vals` entry — a
// step on one ($N.F) the step on its lookup call's result — or none: such a name read through a
// type test or a spread, called, stepped when its value is no call, or a node other than a binding,
// a call, a scalar literal, a plain element literal, a sequence or a map literal (whose reads it
// does not follow).
fn sb_subst(n cx.ProgramNode, names []string, vals []cx.ProgramNode) ?cx.ProgramNode {
	match n {
		cx.ProgramBinding {
			i := names.index(n.name)
			if i < 0 {
				return n
			}
			if n.type_test() != '' || n.is_rest() {
				return none
			}
			if n.path().len > 0 {
				// $N.F of a lookup [$map:get $M K]: the step on the call's result (code.md §6.2)
				v := vals[i]
				if v is cx.ProgramCall && (v as cx.ProgramCall).path().len == 0 {
					return cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
						...(v as cx.ProgramCall).fields()
						path: n.path()
					}))
				}
				return none
			}
			return vals[i]
		}
		cx.ProgramCall {
			if names.index(n.name) >= 0 || names.index(n.name.trim_left('$')) >= 0
				|| names.index('$' + n.name) >= 0 {
				return none
			}
			mut args := []cx.ProgramNode{cap: n.args().len}
			for a in n.args() {
				args << sb_subst(a, names, vals)?
			}
			return cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
				...n.fields()
				args: args
			}))
		}
		cx.ProgramLiteral {
			match n.kind {
				.string_lit, .int_lit, .decimal_lit, .float_lit, .bool_lit, .atom_lit {
					return n
				}
				.cx_element, .sequence_lit, .map_lit {
					if (n.kind == .cx_element && n.name() == '') || n.slots().len > 0 || n.attrs().len > 0
						|| (!isnil(n.x()) && (n.x().path.len > 0 || n.x().def_params.len > 0)) {
						return none
					}
					if !isnil(n.x()) {
						if _ := n.x().name_expr {
							return none
						}
					}
					mut items := []cx.ProgramNode{cap: n.items().len}
					for it in n.items() {
						items << sb_subst(it, names, vals)?
					}
					return cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
						...n.fields()
						items: items
					}))
				}
				else {
					return none
				}
			}
		}
		else {
			return none
		}
	}
}

// ss_plan answers the plan of `f0` over `l` as a [$sum] of a selection over its bindings, or none.
fn ss_plan(f0 cx.ProgramForComp, l &cx.ShapedRecordList, env &MatchEnv) ?SsPlan {
	if isnil(env) || f0.path.len != 0 || f0.clauses.len < 3 || f0.outer_form == .map
		|| f0.yield_form != .sequence || f0.projection.len > 0 || l.flags != 0 {
		return none
	}
	if _ := f0.yield_value {
		return none
	}
	c0 := f0.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' || c0.join {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	if _ := c0.expr {
		return none
	}
	for ops in [sf_select_ops, sf_tree_names, fl_arith_ops] {
		for op in ops {
			if fused_name_rebound(op, env) {
				return none
			}
		}
	}
	keys := fj_keys(l)?
	f := sb_inline(f0, c0.bind, keys, l, env, false)?
	preds := sf_where_preds(f.clauses[1..], c0.bind, keys, l, sf_select_ops, env)?
	y := fl_term_of(f.yield, c0.bind, keys, []string{}, []FlExpr{}, false, l, env)?
	if fl_has_ext(y) || (y.lit && y.op == 0) {
		return none
	}
	mut read := []bool{len: keys.len}
	y.fl_fields_into(mut read)
	if !read.any(it) || !ss_term_ok(y) {
		return none
	}
	mut outs := []FjOut{}
	for i, k in keys {
		if read[i] {
			outs << FjOut{
				name:  k
				side:  0
				field: i
			}
		}
	}
	return SsPlan{
		sf:   SfPlan{
			preds: preds
			ya:    -1
			yb:    -1
		}
		y:    y
		outs: outs
	}
}

// ss_term_ok reports whether ss_term_at reads term `e`: an int or float field, an int or float
// literal, + - * of those.
fn ss_term_ok(e FlExpr) bool {
	if e.op != 0 {
		return e.kids.len >= 2 && e.kids.all(ss_term_ok(it))
	}
	if e.lit {
		return !e.lit_dec
	}
	return e.is_field()
}

// ss_term_at answers term `e` (ss_term_ok) at row `i` of chunk `ch` as the walker folds it: an int
// (false, the value) while every operand so far is an int — none past the i64 — and from the first
// float operand on a float (true, the value), an int operand widened (fl_arith_flt's fold, row by row).
fn ss_term_at(ch &cx.Chunk, e &FlExpr, i int) ?(bool, i64, f64) {
	if e.op != 0 {
		mut isf, mut iv, mut fv := ss_term_at(ch, &e.kids[0], i)?
		for k in 1 .. e.kids.len {
			bf, bi, bv := ss_term_at(ch, &e.kids[k], i)?
			if !isf && !bf {
				iv = fl_arith_step(e.op, iv, bi)?
				continue
			}
			a := if isf { fv } else { f64(iv) }
			b := if bf { bv } else { f64(bi) }
			fv = match e.op {
				`+` { a + b }
				`-` { a - b }
				else { a * b }
			}
			isf = true
		}
		return isf, iv, fv
	}
	if e.lit {
		if e.lit_flt {
			return true, i64(0), e.lit_f
		}
		return false, e.lit_m, 0.0
	}
	c := ch.col(e.field)
	if c.kind() == .float64 {
		return true, i64(0), c.float_value(i)
	}
	if c.kind() == .integer {
		return false, c.int_value(i), 0.0
	}
	return none
}

// sum_select_of answers plan `p`'s sum over `l`: int 0 for no kept row (the walker's [$sum] of
// none), else each kept row's yield (ss_term_at) added to 0.0 left to right in row order; none for
// a yield that is no float, a field with a null or absent cell in a chunk a row is kept from, or a
// chunk the kernels cannot decide.
fn sum_select_of(l &cx.ShapedRecordList, p &SsPlan) ?cx.Node {
	rows := fs_kept_rows(l, &p.sf)?
	if rows.len == 0 {
		return cx.mk_int(0)
	}
	// RULING SUM-270 (a): fixed blocks of 65,536 kept rows, their sums in order (sum_blocks.v)
	mut acc := FBlockSum{}
	mut ci := -1
	mut hi := 0
	for ri, r in rows {
		if r >= hi {
			for ci + 1 < l.chunks.len && r >= l.starts[ci + 1] {
				ci++
			}
			hi = l.starts[ci + 1]
			for o in p.outs {
				c := l.chunks[ci].col(o.field)
				if !c.all_valid() || (c.kind() != .float64 && c.kind() != .integer) {
					return none
				}
			}
		}
		isf, _, v := ss_term_at(l.chunks[ci], &p.y, r - l.starts[ci])?
		if !isf {
			return none
		}
		acc.add(ri, v)
	}
	return cx.mk_float(acc.sum())
}

// eval_sum_select answers [$sum C] for a comprehension sf_plan does not take: ss_plan's sum when it
// takes it, else the call's own path. Its plan record names the selection's [where]s (:filter /
// :lookup) and the yield's fold (:sum).
@[noinline]
fn eval_sum_select(c &cx.ProgramCall, f cx.ProgramForComp, l &cx.ShapedRecordList, mut env MatchEnv) !cx.Node {
	p := ss_plan(f, l, &env) or { return eval_sum_column_own(c, mut env) }
	r := sum_select_of(l, &p) or { return eval_sum_column_own(c, mut env) }
	source, srcv := plan_source_of(f, mut env)
	if source != '' {
		mut pr := plan_run_begin(&cx.ProgramForComp{
			...f
		}, source, srcv)
		pr.fused = true
		pr.cores = fused_workers(l.chunks.len)
		pr.set(0, 'kernel', 'scan')
		pr.set(1, 'kernel', 'filter')
		mut cols := []string{}
		for pd in p.sf.preds {
			for fi in sf_pred_fields(pd) {
				k := l.chunks[0].keys()[fi].key_value.string_value()
				if k !in cols {
					cols << k
				}
			}
		}
		for o in p.outs {
			if o.name !in cols {
				cols << o.name
			}
		}
		pr.columns = cols
		plan_record(mut pr, cx.mk_null())
	}
	g_fused_sum_filter_runs++
	g_fused_runs++
	return r
}

// sb_inline_grouped answers grouped comprehension `f` with each binding before its [group-by] that
// is a lookup [$map:get $M $r.K] by a field of `bind`'s records (sb_lookup_ok) and that nothing
// after the [group-by] reads dropped, and its reads in the [where]s, bindings and key before it
// replaced by the lookup (a step $N.F by the step on the lookup's result) — cx-core-code#272, TPC-H
// q16's [= $p [$map:get $parts $x.ps_partkey]] [group-by ($p.p_brand, $p.p_type, $p.p_size)], a
// record-valued lookup the grouped pass reads field by field (fl_get_call). None when no binding
// is so dropped, or a read is one sb_subst does not follow.
fn sb_inline_grouped(f cx.ProgramForComp, l &cx.ShapedRecordList, env &MatchEnv) ?cx.ProgramForComp {
	if isnil(env) || f.clauses.len < 3 {
		return none
	}
	c0 := f.clauses[0]
	keys := fj_keys(l)?
	mut barrier := -1
	for j in 1 .. f.clauses.len {
		if f.clauses[j].kind == .group_by {
			barrier = j
			break
		}
	}
	if barrier < 0 {
		return none
	}
	spec := YieldSpec{
		expr:       f.yield
		value_expr: f.yield_value
		form:       f.yield_form
	}
	mut names := []string{}
	mut vals := []cx.ProgramNode{}
	mut out := []cx.ProgramForClause{cap: f.clauses.len}
	out << c0
	for j in 1 .. f.clauses.len {
		c := f.clauses[j]
		if j > barrier || c.join || c.join_on || c.kind == .generator {
			if j <= barrier && names.len > 0 {
				return none
			}
			out << c
			continue
		}
		if _ := c.pattern {
			return none
		}
		if j == barrier || c.kind == .filter || c.kind == .binding {
			e0 := c.expr or { return none }
			e := sb_subst(e0, names, vals)?
			if c.kind == .binding && c.bind != '' && c.bind != c0.bind && c.bind !in names
				&& sb_lookup_ok(e, c0.bind, keys, l, env)
				&& !for_rest_reads_name(f.clauses, barrier + 1, spec, env.state, c.bind) {
				// a dropped binding that may refuse is followed by no [where] (sb_inline's rule)
				if sb_steps_a_call(e) && f.clauses[j + 1..barrier].any(it.kind == .filter) {
					return none
				}
				names << c.bind
				vals << e
				continue
			}
			out << cx.ProgramForClause{
				...c
				expr: e
			}
			continue
		}
		return none
	}
	if names.len == 0 {
		return none
	}
	return cx.ProgramForComp{
		...f
		clauses: out
	}
}
