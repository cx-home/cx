@[has_globals]
module code

import cx
import os

// fused_unnest.v — https://github.com/cx-home/cx-core-code/issues/339 piece P7 fa-unnest (LEVERS U1,
// H2O g8 at one core; fused_unnest_test.v).
//
// A comprehension of two generators, the first over a shaped record list and the second over one
// list field of the first's record, yielding a record of plain fields of that record and of the
// item,
//
//   [?to-array [?for [in $g [?to-array [?for … [group-by $r.id6] [yield {id6: $key, top: …}]]]]
//                    [in $v $g.top] [yield {id6: $g.id6, largest_v3: $v}]]]       (H2O g1q8)
//
// answers its columns directly: each $g.K gathered at the record of every item (gather_field), the
// items of the list column in row order — no record per group, no frame, no binding per item. The
// list is a name bound to a shaped record list, or a comprehension (or its [?to-array] /
// [?to-sequence]) written in place: that source is evaluated once, where the walker evaluates it
// (eval_for_source), and the comprehension runs over a binding of its value, as a reader written
// in place does (eval_for_comp_inline_reader) — so when the value is no list the unnest reads, the
// walker walks it with nothing evaluated twice.
//
// The answer is the walker's: the walker's comprehension over a shaped record list collects its
// records into a shaped record list of the same fields in the yield's key order
// (eval_for_comp_list_columnar), and an empty one is that builder's empty answer. Read so only
// when every list cell is present and not null and its items are all ints or all floats (none
// null), every field read is present and not null in every record, and the field gathers
// (gather_field); anything else is the walker's, before any answer is written.
//
// Before this pass the compiled tier wrote g1q8's outer loop as native code over the inner
// comprehension's opaque answer (CCtx.col_flat: a record and two host calls per group); that shape
// is now handed to the interpreter whole (col_flat answers false for it), where this pass takes it.

// g_fa_unnest_runs counts the comprehensions the unnest answered (fused_unnest_test.v);
// fa_unnest_env_off (CX_FA_UNNEST=0) and g_fa_unnest_off (a test's): the walker runs them.
__global g_fa_unnest_runs = u64(0)
__global g_fa_unnest_off = false

const fa_unnest_env_off = os.getenv('CX_FA_UNNEST') == '0'

// fu_src_name is the binding an in-place source is read through: no program names it.
const fu_src_name = ' unnest'

// FuShape is the comprehension's shape: the binders, the list field the second generator walks,
// and each yielded key with what it reads (field '' = the item).
struct FuShape {
	gbind string
	vbind string
	list  string
	keys  []string
	reads []string
}

// fu_member_of answers the field `n` reads of the record `bind` — `$bind.F`, one plain member step
// — or none.
fn fu_member_of(n cx.ProgramNode, bind string) ?string {
	if n !is cx.ProgramBinding {
		return none
	}
	b := n as cx.ProgramBinding
	if b.name != bind || b.path().len != 1 || b.type_test() != '' || b.is_rest() {
		return none
	}
	st := b.path()[0]
	if st.kind != .member || st.predicates.len > 0 || st.computed_name != '' || st.name == '' {
		return none
	}
	return st.name
}

// fu_shape answers `f`'s shape when it is one the unnest takes (the clauses and the yield only;
// nothing is evaluated), or none.
fn fu_shape(f &cx.ProgramForComp) ?FuShape {
	if f.clauses.len != 2 || f.path.len > 0 || f.projection.len > 0 || f.outer_form == .map
		|| f.yield_form != .sequence {
		return none
	}
	if _ := f.yield_value {
		return none
	}
	c0 := f.clauses[0]
	c1 := f.clauses[1]
	for c in [c0, c1] {
		if c.kind != .generator || c.bind == '' || c.bind == '_' || c.join || c.per_group {
			return none
		}
		if _ := c.pattern {
			return none
		}
		if _ := c.expr {
			return none
		}
	}
	if c0.bind == c1.bind {
		return none
	}
	s1 := c1.source or { return none }
	list := fu_member_of(s1, c0.bind) or { return none }
	y := f.yield
	if y !is cx.ProgramLiteral {
		return none
	}
	yl := y as cx.ProgramLiteral
	if yl.kind != .map_lit || yl.items().len == 0 || yl.attrs().len > 0 || yl.slots().len > 0 {
		return none
	}
	ks := yl.keys()
	if ks.len != yl.items().len {
		return none
	}
	dk := yl.decl_kinds()
	mut keys := []string{cap: ks.len}
	mut reads := []string{cap: ks.len}
	for i, k in ks {
		if k == '' || k == cx.computed_entry_key_marker || (i < dk.len && dk[i] != '') || k in keys {
			return none
		}
		yi := yl.items()[i]
		if fp_is_bind(yi, c1.bind) {
			reads << ''
		} else if fld := fu_member_of(yi, c0.bind) {
			reads << fld
		} else {
			return none
		}
		keys << k
	}
	return FuShape{
		gbind: c0.bind
		vbind: c1.bind
		list:  list
		keys:  keys
		reads: reads
	}
}

// fu_inline_src: `n` is a comprehension written in place, as is or under one [?to-array] /
// [?to-sequence] — the sources the unnest evaluates itself.
fn fu_inline_src(n cx.ProgramNode) bool {
	if n is cx.ProgramForComp {
		return true
	}
	if n is cx.ProgramDirective {
		return n.name in ['to-array', 'to-sequence'] && n.path().len == 0 && n.slots().len == 1
			&& n.slots()[0].kind == .positional && n.slots()[0].value is cx.ProgramForComp
	}
	return false
}

// eval_for_comp_fused_unnest answers `f` from its source's columns: (its answer, true); (_, false)
// — nothing was evaluated, the walker runs it.
@[noinline]
fn eval_for_comp_fused_unnest(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !(cx.Node, bool) {
	if fa_unnest_env_off || g_fa_unnest_off || fused_off || g_fused_force_off
		|| !isnil(env.eval_budget) || (!isnil(env.state) && env.state.strict) {
		return cx.Node{}, false
	}
	sh := fu_shape(&f) or { return cx.Node{}, false }
	src := f.clauses[0].source or { return cx.Node{}, false }
	if src is cx.ProgramBinding {
		if src.path().len > 0 || src.type_test() != '' || src.is_rest() {
			return cx.Node{}, false
		}
		sv := env.bind_get(src.name) or { return cx.Node{}, false }
		l := sv.shaped_record_list() or { return cx.Node{}, false }
		r := fu_answer(f, sh, l) or { return cx.Node{}, false }
		fu_ran(sh, mut pr)
		return r, true
	}
	if !fu_inline_src(src) {
		return cx.Node{}, false
	}
	// the source, once, where the walker evaluates it; then the comprehension over a binding of it
	v := eval_for_source(src, mut env) or {
		e := unwrap_guard_err(err)!
		return e, true
	}
	if l := v.shaped_record_list() {
		if r := fu_answer(f, sh, l) {
			fu_ran(sh, mut pr)
			return r, true
		}
	}
	mut frame := env.clone_frame_sharing_closures()
	frame.bind_set(fu_src_name, v)
	mut clauses := f.clauses.clone()
	clauses[0] = cx.ProgramForClause{
		...f.clauses[0]
		source: cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
			name: fu_src_name
		}))
	}
	return eval_for_comp_body(cx.ProgramForComp{ ...f, clauses: clauses }, mut frame, mut pr)!, true
}

fn fu_ran(sh FuShape, mut pr PlanRun) {
	pr.fused = true
	pr.set(0, 'kernel', 'scan')
	pr.set(1, 'kernel', 'unnest')
	pr.columns = [sh.list]
	g_fused_runs++
	g_fa_unnest_runs++
}

// fu_answer is the comprehension's answer over `l`, or none — the walker's (nothing written).
fn fu_answer(f cx.ProgramForComp, sh FuShape, l &cx.ShapedRecordList) ?cx.Node {
	if l.chunks.len == 0 || !l.chunks[0].is_records() {
		return none
	}
	keys := l.chunks[0].keys().map(it.key_value.string_value())
	jl := keys.index(sh.list)
	if jl < 0 {
		return none
	}
	mut jr := []int{len: sh.reads.len, init: -1}
	for i, rd in sh.reads {
		if rd != '' {
			jr[i] = keys.index(rd)
			if jr[i] < 0 {
				return none
			}
		}
	}
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return none
		}
		ks := ch.keys()
		for x, k in keys {
			if ks[x].key_value.string_value() != k {
				return none
			}
		}
		lc := ch.col(jl)
		if lc.kind() != .list || lc.absent_count() != 0 || !lc.all_valid() {
			return none
		}
		for j in jr {
			if j >= 0 {
				c := ch.col(j)
				if c.absent_count() != 0 || !c.all_valid() {
					return none
				}
			}
		}
	}
	// the items in row order, each with its record
	mut recs := []int{cap: l.len() * 2}
	mut flts := []f64{}
	mut ints := []i64{}
	mut kind := cx.ScalarType.null_type
	mut base := 0
	for ch in l.chunks {
		lc := ch.col(jl)
		for i in 0 .. ch.rows {
			cell := lc.cell(i)
			if !cell.is_array_node() {
				return none
			}
			for item in cell.array_items() {
				if !item.is_scalar_node() || item.is_null() {
					return none
				}
				sk := item.scalar_kind()
				if kind == .null_type {
					if sk != .float_type && sk != .int_type {
						return none
					}
					kind = sk
				} else if sk != kind {
					return none
				}
				sv := item.scalar_value()
				if kind == .float_type {
					if !sv.is_float() {
						return none
					}
					flts << sv.float_value()
				} else {
					if !sv.is_int() {
						return none
					}
					ints << sv.int_value()
				}
				recs << base + i
			}
		}
		base += ch.rows
	}
	name := if f.outer_form == .array { arr_marker_name } else { '' }
	n := recs.len
	if n == 0 {
		mut sink := cx.new_record_list_builder()
		return columnar_sink_answer(f, mut sink)
	}
	mut chunks := []&cx.Chunk{cap: (n + cx.chunk_rows_max - 1) / cx.chunk_rows_max}
	for lo := 0; lo < n; lo += cx.chunk_rows_max {
		hi := if lo + cx.chunk_rows_max < n { lo + cx.chunk_rows_max } else { n }
		mut cols := []&cx.Column{cap: sh.keys.len}
		for j in jr {
			if j < 0 {
				cols << if kind == .float_type {
					cx.column_of_floats(flts[lo..hi])
				} else {
					cx.column_of_ints(ints[lo..hi])
				}
			} else {
				cols << l.gather_field(j, recs[lo..hi])?
			}
		}
		chunks << cx.chunk_over(sh.keys, cols, hi - lo)?
	}
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}
