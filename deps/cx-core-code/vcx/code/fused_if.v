module code

import cx

// fused_if.v — a conditional as a kernel column (cx-core-code#163 lever 11: TPC-H q12 …;
// cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [= $hi [?if [or [= $p "1-URGENT"] [= $p "2-HIGH"]] [then 1] [else 0]]]      [= $lo [- 1 [?if …]]]
//
// A binding's [?if COND [then A] [else B]] — COND an and / or / not of comparisons of kernel
// operands (fl_cmp_parse, lever 9: fields, lookups, bindings of those, int or text literals), A and
// B kernel terms (fl_term_of: int, decimal or float literals, fields, casts, bindings, arithmetic, another
// [?if]) — answers, for each row, the branch the walker's eval_if chooses: COND's truth, a
// comparison's as the walker compares (ints by value, texts by code point), and / or of every
// argument (the walker evaluates them all before it combines), not of one. The two branches are of
// one kind and, for decimals, one scale, so the column is one kind; otherwise, and for a chunk whose
// comparison operands are of two kinds, the walker runs the comprehension. A row whose condition or
// chosen branch reads a missing lookup value is marked missing (fl_scan's bail for a kept row).
// Anything else — no [else], a COND that is no comparison tree, a branch that is no kernel term —
// answers none at the plan.

// FlCond is a condition tree: a comparison leaf (`op` 0), or an and (`a`) / or (`o`) of its kids,
// or a not (`n`) of its one kid.
@[heap]
struct FlCond {
	op   u8
	leaf FlCmp
	kids []FlCond
}

// fl_if_of answers `e` as a conditional kernel, or none.
fn fl_if_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv, shadowed bool) ?FlExpr {
	if isnil(env) || e !is cx.ProgramDirective {
		return none
	}
	d := e as cx.ProgramDirective
	if d.name != 'if' || d.path().len > 0 || d.slots().len == 0 {
		return none
	}
	validate_if_clauses(d) or { return none }
	then_e := directive_clause(d, 'then') or { return none }
	else_e := directive_clause(d, 'else') or { return none }
	cond := fl_cond_of(d.slots()[0].value, bind, keys, l, names, exprs, env)?
	a := fl_term_of(then_e, bind, keys, names, exprs, shadowed, l, env)?
	b := fl_term_of(else_e, bind, keys, names, exprs, shadowed, l, env)?
	// two literals of two kinds: never one column (of two decimal scales: a decx column, lever 14)
	if a.lit && b.lit && a.lit_dec != b.lit_dec {
		return none
	}
	// a float literal beside an int literal (cx-core-code#272): two kinds, never one column
	if a.lit && b.lit && a.lit_flt != b.lit_flt {
		return none
	}
	return FlExpr{
		iff:  &cond
		kids: [a, b]
	}
}

// fl_cond_of answers condition `n` as a tree of comparisons, or none.
fn fl_cond_of(n cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, names []string, exprs []FlExpr, env &MatchEnv) ?FlCond {
	if el := sf_elem_bool(n, ['and', 'or'], 1) {
		if fused_name_rebound(el.name(), env) {
			return none
		}
		mut kids := []FlCond{cap: el.items().len}
		for it in el.items() {
			kids << fl_cond_of(it, bind, keys, l, names, exprs, env)?
		}
		return FlCond{
			op:   if el.name() == 'and' { `a` } else { `o` }
			kids: kids
		}
	}
	if nt := sf_elem_bool(n, ['not'], 1) {
		if nt.items().len != 1 || fused_name_rebound('not', env) {
			return none
		}
		k := fl_cond_of(nt.items()[0], bind, keys, l, names, exprs, env)?
		return FlCond{
			op:   `n`
			kids: [k]
		}
	}
	c := fl_cmp_parse(n, false, bind, keys, l, names, exprs, env)?
	return FlCond{
		leaf: c
	}
}

// fl_cond_rows answers each row's truth of `c` over chunk `ch`: 1 true, 0 false, -1 a row that reads
// a missing value; none for a comparison of operands of two kinds anywhere in the chunk.
fn fl_cond_rows(ch &cx.Chunk, c &FlCond) ?[]i8 {
	rows := ch.rows
	mut t := []i8{len: rows}
	if c.op == 0 {
		cvs := fl_cmp_vecs(ch, [c.leaf])?
		cv := unsafe { &cvs[0] }
		if fl_operand_is_text(&cv.a, &cv.va) != fl_operand_is_text(&cv.b, &cv.vb) {
			return none
		}
		// cx-core-code#309 piece 113 (cond_dict): a text of few values against a literal,
		// answered once a value (fused_cond_dict.v)
		if fl_cond_dict_rows(cv, rows, mut t) {
			return t
		}
		for i in 0 .. rows {
			t[i] = i8(fl_cmp_keeps(cv, i))
		}
		return t
	}
	if c.op == `n` {
		k := fl_cond_rows(ch, &c.kids[0])?
		for i in 0 .. rows {
			t[i] = if k[i] < 0 { i8(-1) } else { i8(1 - k[i]) }
		}
		return t
	}
	// and / or: the walker evaluates every argument, then combines; a row any argument cannot read
	// is the walker's
	for i in 0 .. rows {
		t[i] = if c.op == `a` { i8(1) } else { i8(0) }
	}
	for kc in c.kids {
		k := fl_cond_rows(ch, &kc)?
		for i in 0 .. rows {
			if t[i] < 0 {
				continue
			}
			if k[i] < 0 {
				t[i] = -1
			} else if c.op == `a` {
				t[i] = if t[i] == 1 && k[i] == 1 { i8(1) } else { i8(0) }
			} else {
				t[i] = if t[i] == 1 || k[i] == 1 { i8(1) } else { i8(0) }
			}
		}
	}
	return t
}

// fl_if_vec is conditional kernel `e` over chunk `ch`: each row's chosen branch, ints or decimals at
// the branches' one scale; a row whose condition or chosen branch reads a missing value marked so.
// Decimal branches of two scales (lever 14) answer a decx column: each row's chosen mantissa at its
// branch's own scale, the value the walker's eval_if answers for that row.
fn fl_if_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	rows := ch.rows
	t := fl_cond_rows(ch, e.iff)?
	av := fl_vec(ch, e.kids[0])?
	bv := fl_vec(ch, e.kids[1])?
	adec := av.vk == .dec || av.vk == .decx
	bdec := bv.vk == .dec || bv.vk == .decx
	if adec && bdec && (av.vk == .decx || bv.vk == .decx || av.scale != bv.scale) {
		return fl_if_vec_mixed(t, &av, &bv, rows)
	}
	// float branches (cx-core-code#272: TPC-H q8's [then $vol] [else 0.00e0]): each row's chosen
	// branch's f64 as eval_if answers it, -0.0 and NaN carried as they are; a float beside an int or
	// a decimal branch is two kinds in one column, the walker's
	if av.vk == .float_ && bv.vk == .float_ {
		return fl_if_vec_flt(t, &av, &bv, rows)
	}
	if av.vk != bv.vk || (av.vk != .int_ && av.vk != .dec)
		|| (av.vk == .dec && av.scale != bv.scale) {
		return none
	}
	mut out := []i64{len: rows}
	mut miss := []bool{}
	for i in 0 .. rows {
		mut m := t[i] < 0
		if !m {
			if t[i] == 1 {
				if av.miss.len > 0 && av.miss[i] {
					m = true
				} else {
					out[i] = av.ints[i]
				}
			} else {
				if bv.miss.len > 0 && bv.miss[i] {
					m = true
				} else {
					out[i] = bv.ints[i]
				}
			}
		}
		if m {
			if miss.len == 0 {
				miss = []bool{len: rows}
			}
			miss[i] = true
		}
	}
	return FlVec{
		vk:    av.vk
		ints:  out
		scale: av.scale
		miss:  miss
	}
}

// fl_has_if reports whether kernel `e` holds a conditional (the aggregate kernels do not read one).
fn fl_has_if(e FlExpr) bool {
	if !isnil(e.iff) {
		return true
	}
	for k in e.kids {
		if fl_has_if(k) {
			return true
		}
	}
	return false
}

// fl_cond_fields_into marks every field condition `c` reads.
fn fl_cond_fields_into(c &FlCond, mut read []bool) {
	if c.op == 0 {
		for o in [c.leaf.a, c.leaf.b] {
			if !o.is_c {
				o.e.fl_fields_into(mut read)
			}
		}
		return
	}
	for k in c.kids {
		fl_cond_fields_into(&k, mut read)
	}
}

// fl_if_vec_mixed is a conditional over decimal branches of two scales (lever 14): the decx column of
// each row's chosen mantissa at that branch's own scale (a decx branch's row scale, a dec branch's
// column scale); a row whose condition or chosen branch reads a missing value marked so.
fn fl_if_vec_mixed(t []i8, av &FlVec, bv &FlVec, rows int) ?FlVec {
	mut out := []i64{len: rows}
	mut rsc := []i32{len: rows}
	mut miss := []bool{}
	mut wide := if av.scale > bv.scale { av.scale } else { bv.scale }
	for i in 0 .. rows {
		mut m := t[i] < 0
		if !m {
			v := if t[i] == 1 { av } else { bv }
			if v.miss.len > 0 && v.miss[i] {
				m = true
			} else {
				out[i] = v.ints[i]
				rsc[i] = if v.vk == .decx { v.rsc[i] } else { v.scale }
				if rsc[i] > wide {
					wide = rsc[i]
				}
			}
		}
		if m {
			if miss.len == 0 {
				miss = []bool{len: rows}
			}
			miss[i] = true
		}
	}
	return FlVec{
		vk:    .decx
		ints:  out
		scale: wide
		rsc:   rsc
		miss:  miss
	}
}

// fl_if_vec_flt is a conditional over float branches (cx-core-code#272): the float column of each
// row's chosen branch's value; a row whose condition or chosen branch reads a missing value marked
// so (fl_scan's bail for a kept row).
fn fl_if_vec_flt(t []i8, av &FlVec, bv &FlVec, rows int) ?FlVec {
	mut out := []f64{len: rows}
	mut miss := []bool{}
	for i in 0 .. rows {
		mut m := t[i] < 0
		if !m {
			v := if t[i] == 1 { av } else { bv }
			if v.miss.len > 0 && v.miss[i] {
				m = true
			} else {
				out[i] = v.flts[i]
			}
		}
		if m {
			if miss.len == 0 {
				miss = []bool{len: rows}
			}
			miss[i] = true
		}
	}
	return FlVec{
		vk:   .float_
		flts: out
		miss: miss
	}
}
