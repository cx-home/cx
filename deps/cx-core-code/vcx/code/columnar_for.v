module code

import cx

// columnar_for.v: comprehensions over the columnar layout (cx-core-data#76, design
// cx-core-data:spec/02-working/columnar.md §4.2–§4.3; cx-private#1957).
//
// A reader's builder (design §4.3). A comprehension whose first generator walks a reader's rows
// (csv:rows, xlsx:rows) not yet read, and whose clauses only bind, filter, generate and bound,
// collects its yields into a RecordListBuilder instead of an item list: the records it yields
// land in Arrow-layout chunks as they are made, so the collected list holds its columns and not
// one boxed map per row. The answer is the shaped record list as a value
// (cx.mk_shaped_record_list): every reader that does not know the columns reads its records as
// maps (node form at the boundary), and the walks below read them a record at a time. Items
// that are not records (a row's [err]) keep their place in it.
//
// A list of records read back from columns is the list of maps that was yielded
// (cx-core-data columns_corpus_test.v; conformance/stdlib/csv.cxd csv-1957-* check the comprehension).

// columnar_for_sink_ok reports whether `f` collects through a RecordListBuilder: one that
// answers a sequence or an array of its yields, whose first clause walks a reader's rows not yet
// read through a binding (`[in $r $rows]`, so its source evaluates without effect), and whose
// other clauses are generators, filters, bindings and bounds.
fn columnar_for_sink_ok(f cx.ProgramForComp, mut env MatchEnv) bool {
	sb := columnar_sink_source(f) or { return false }
	v := env.bind_get(sb.name) or { return false }
	if !v.is_iterator_node() {
		return false
	}
	it := v.iterator_node()
	if it.source_kind != .iter_host_pull || it.exhausted || it.memo.len > 0 || it.memo_base > 0
		|| it.consumed > 0 || it.source_args.len == 0 {
		return false
	}
	name := scalar_text_of(it.source_args[0])
	return name == host_pull_csv_rows || name == host_pull_xlsx_rows
		|| name == host_pull_csv_schema_rows || name == host_pull_csv_typed_rows
}

// columnar_sink_source answers the binding `f`'s first generator walks when the rest of `f` is one a
// RecordListBuilder collects: `f` answers a sequence or an array of its yields, its first clause
// walks a binding (`[in $r $x]`, so its source evaluates without effect), and its other clauses
// are generators, filters, bindings and bounds.
fn columnar_sink_source(f cx.ProgramForComp) ?cx.ProgramBinding {
	if f.path.len > 0 || f.yield_form != .sequence || f.outer_form == .map || f.clauses.len == 0 {
		return none
	}
	if _ := f.yield_value {
		return none
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	if _ := c0.expr {
		return none
	}
	src := c0.source or { return none }
	if src !is cx.ProgramBinding {
		return none
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return none
	}
	for c in f.clauses[1..] {
		match c.kind {
			.generator, .filter, .binding, .limit, .take, .drop {}
			else { return none }
		}
	}
	return sb
}

// yield_builds_record reports whether a [yield]'s expression builds a record: a map literal, or an
// [?if] with such a branch (the other branch may be the source's own record). Only such a yield needs
// the RecordListBuilder over a shaped record list: a yield of scalars or of the source's records is
// one the compiled path runs (fused_differential_test: a compiled comprehension over a shaped list
// never builds its twin), and it answers the plain list either way (columnar_sink_answer).
fn yield_builds_record(n cx.ProgramNode) bool {
	match n {
		cx.ProgramLiteral {
			return n.kind == .map_lit
		}
		cx.ProgramDirective {
			if n.name != 'if' {
				return false
			}
			for label in ['then', 'else'] {
				if e := directive_clause(n, label) {
					if yield_builds_record(e) {
						return true
					}
				}
			}
			return false
		}
		else {
			return false
		}
	}
}

// columnar_list_sink_ok reports whether `f` is a comprehension over a shaped record list that a
// RecordListBuilder collects (columnar.md §4.3: a [yield] whose records share a shape is a
// builder): its yield builds a record (yield_builds_record), its first generator walks a binding
// whose value is a shaped record list, and the rest of it is one columnar_sink_source admits.
fn columnar_list_sink_ok(f cx.ProgramForComp, mut env MatchEnv) bool {
	sb := columnar_sink_source(f) or { return false }
	if !yield_builds_record(f.yield) {
		return false
	}
	v := env.bind_get(sb.name) or { return false }
	if _ := v.shaped_record_list() {
		return true
	}
	return false
}

// eval_for_comp_list_columnar runs `f` (columnar_list_sink_ok) as the walker does — the generator
// walks the list a record at a time (columnar_list_walk) — its yields into a RecordListBuilder,
// and answers the collected list (columnar_sink_answer).
fn eval_for_comp_list_columnar(f cx.ProgramForComp, mut env MatchEnv) !cx.Node {
	mut frame := env.clone_frame_sharing_closures()
	mut limit_state := build_for_limit_state(f.clauses, mut frame) or {
		return unwrap_guard_err(err)
	}
	mut sink := cx.new_record_list_builder()
	limit_state.rec_sink = sink
	spec := YieldSpec{
		expr:       f.yield
		value_expr: f.yield_value
		form:       f.yield_form
	}
	mut unused := []cx.Node{}
	run_for_clauses(f.clauses, 0, spec, mut frame, mut unused, mut limit_state) or {
		return unwrap_guard_err(err)
	}
	return columnar_sink_answer(f, mut sink)
}

// columnar_sink_answer is a collected comprehension's value: a shaped record list when the
// builder holds a record, else the plain list of its items (the outer form's marker either way).
fn columnar_sink_answer(f cx.ProgramForComp, mut sink cx.RecordListBuilder) cx.Node {
	name := if f.outer_form == .array { arr_marker_name } else { '' }
	list := sink.finish()
	for ch in list.chunks {
		if ch.is_records() {
			return cx.mk_shaped_record_list(name, list)
		}
	}
	if name == arr_marker_name {
		return mk_arr_value(list.records()) // cx-examples#249: the compact array value
	}
	return cx.mk_element(cx.Element{
		name:  name
		items: list.records()
	})
}

// eval_for_comp_columnar runs `f` (columnar_for_sink_ok) as eval_for_comp does, its yields into a
// RecordListBuilder, and answers the collected list: a shaped record list when it holds a record,
// else the plain list of its items.
fn eval_for_comp_columnar(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !cx.Node {
	// cx-home/v#107 L3: the loader site (the default: CX_GC_EPOCH_LOAD unset or 1; bounded) — a load that leaves
	// 64 MB or more live takes an epoch at its return (gc_epoch_load_after)
	live0 := gc_epoch_load_live()
	r := eval_for_comp_columnar_load(f, mut env, mut pr)!
	gc_epoch_load_after(live0, r)
	return r
}

fn eval_for_comp_columnar_load(f cx.ProgramForComp, mut env MatchEnv, mut pr PlanRun) !cx.Node {
	// cx-core-code#168: a load of plain fields and casts reads the file into columns at once
	// (fused_load_*.v); none — the builder walk below runs it
	if r := eval_for_comp_fused_load(f, mut env, mut pr) {
		c0l := f.clauses[0]
		srcl := (c0l.source or { return r }) as cx.ProgramBinding
		svl := env.bind_get(srcl.name) or { return r }
		mut hitl := unsafe { &cx.IteratorNode(svl.iterator_node()) }
		columnar_reader_walked(mut hitl)
		return r
	}
	mut frame := env.clone_frame_sharing_closures()
	mut limit_state := build_for_limit_state(f.clauses, mut frame) or {
		return unwrap_guard_err(err)
	}
	mut sink := cx.new_record_list_builder()
	limit_state.rec_sink = sink
	spec := YieldSpec{
		expr:       f.yield
		value_expr: f.yield_value
		form:       f.yield_form
	}
	// The first generator pulls the reader's rows itself, holding none of them: csv:rows and
	// xlsx:rows are single-use (csv.md §3.1: a second walk is CXER0105), so the walk leaves the
	// source walked as a counting read does, and a row's [err] is that row's item.
	c0 := f.clauses[0]
	src_name := (c0.source or { return error('cx-err:CXER0001: generator missing source') }) as cx.ProgramBinding
	sv := frame.bind_get(src_name.name) or { return error('cx-err:CXER0001: unbound source') }
	mut hit := unsafe { &cx.IteratorNode(sv.iterator_node()) }
	mut unused := []cx.Node{}
	rows := columnar_reader_walk(c0, f.clauses, spec, mut hit, mut frame, mut unused, mut
		limit_state) or {
		columnar_reader_walked(mut hit)
		return unwrap_guard_err(err)
	}
	columnar_reader_walked(mut hit)
	// cx-private#2047: a reader that held no row (a header alone) left a fused pass nothing to do —
	// the walk's answer over nothing is the answer, no decline (as for_source_empty's)
	pr.empty = rows == 0
	// cx-core-code#309 slice B2: a big table's load makes the statement arena's reserve resident
	st_load_rows(rows)
	return columnar_sink_answer(f, mut sink)
}

// columnar_reader_walk walks the reader's rows as the first generator and answers how many it read.
fn columnar_reader_walk(c0 cx.ProgramForClause, clauses []cx.ProgramForClause, spec YieldSpec,
	mut hit cx.IteratorNode, mut frame MatchEnv, mut unused []cx.Node, mut limit_state ForLimitState) !int {
	mut k := 0
	for limit_state.remaining != 0 {
		item := host_pull_next(mut hit) or { break }
		mut next := frame.clone_frame_sharing_closures()
		if bind_for_item(c0, item, k, mut next)! {
			run_for_clauses(clauses, 1, spec, mut next, mut unused, mut limit_state)!
		}
		k++
	}
	return k
}

// columnar_reader_walked leaves a reader's rows walked: the rows read are gone (a second walk is
// CXER0105, as a single reader's trimmed prefix is).
fn columnar_reader_walked(mut hit cx.IteratorNode) {
	hit.exhausted = true
	hit.memo_base = hit.consumed
}

// columnar_sink_push is the yield leaf's collection into a RecordListBuilder: the sequence yield's
// rule (one yield, one item; the empty sequence contributes nothing, #1690) applied as the item
// list's shaping pass applies it.
fn columnar_sink_push(mut s ForLimitState, result cx.Node) {
	s.rec_sink_n++
	if result.is_element() {
		el := result.element_head()
		if el.name == seq_marker_name && el.items.len == 0 {
			if _ := result.shaped_record_list() {
			} else {
				return
			}
		}
	}
	mut sk := s.rec_sink
	sk.push_item(result)
}

// columnar_list_walk walks a shaped record list a record at a time as the generator `c` (the
// walk over its items would build every record first, design §4.2).
fn columnar_list_walk(l &cx.ShapedRecordList, c cx.ProgramForClause, clauses []cx.ProgramForClause,
	idx int, spec YieldSpec, mut env MatchEnv, mut out []cx.Node, mut limit_state ForLimitState) ! {
	n := l.len()
	mut k := 0
	for ch in l.chunks {
		for r in 0 .. ch.rows {
			if limit_state.remaining == 0 {
				return
			}
			item := ch.record(r)
			mut next := env.clone_frame_sharing_closures()
			if bind_for_item(c, item, k, mut next)! {
				run_for_clauses(clauses, idx + 1, spec, mut next, mut out, mut limit_state)!
			}
			k++
		}
	}
	_ = n
}

// for_inline_src_name is the binding a reader written in place is read through: no program names
// a binding with a space.
const for_inline_src_name = ' rows'

// for_inline_reader_call answers the call of `f`'s first generator when it is written in place, its
// name reads a reader's rows (`[in $r [$csv:rows …]]`, `xlsx:rows`), and the rest of `f` is one the
// RecordListBuilder collects (columnar_for_sink_ok) with no bound: a bound's expression is evaluated
// before the source by the walker, so the source is evaluated first only where no bound stands.
fn for_inline_reader_call(f cx.ProgramForComp) ?cx.ProgramCall {
	if f.path.len > 0 || f.yield_form != .sequence || f.outer_form == .map || f.clauses.len == 0 {
		return none
	}
	if _ := f.yield_value {
		return none
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	if _ := c0.expr {
		return none
	}
	src := c0.source or { return none }
	if src !is cx.ProgramCall {
		return none
	}
	call := src as cx.ProgramCall
	if call.path().len > 0 || !(call.name.ends_with(':rows') || call.name.ends_with(':rows-with-schema')) {
		return none
	}
	for c in f.clauses[1..] {
		match c.kind {
			.generator, .filter, .binding {}
			else { return none }
		}
	}
	return call
}

// eval_for_comp_inline_reader runs `f` (for_inline_reader_call) as eval_for_comp_body does: its
// source `call` evaluated once, as the walker evaluates a generator's source (an [err] answered as
// the comprehension's value), then `f` over a binding of that value in a frame of its own — so a
// reader's rows collect into a shaped record list as through `[= $rows …] [in $r $rows]`.
fn eval_for_comp_inline_reader(f cx.ProgramForComp, call cx.ProgramCall, mut env MatchEnv, mut pr PlanRun) !cx.Node {
	v := eval_for_source(cx.ProgramNode(call), mut env) or { return unwrap_guard_err(err) }
	mut frame := env.clone_frame_sharing_closures()
	frame.bind_set(for_inline_src_name, v)
	mut clauses := f.clauses.clone()
	clauses[0] = cx.ProgramForClause{
		...f.clauses[0]
		source: cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
			name: for_inline_src_name
			pos:  call.pos()
		}))
	}
	return eval_for_comp_body(cx.ProgramForComp{ ...f, clauses: clauses }, mut frame, mut pr)
}
