module store

import code
import cx

// store_name_index.v — the element-name index (store.md §6.5a,
// cx-platform-store#43): the plan's secondary index wired into the query
// path. For each element name it keeps the doc_order positions of the
// documents holding at least one element of that name, ascending, so a path
// query whose leading name steps must all be present in a document visits
// only the documents holding every one of those names — the intersection of
// their postings — instead of decoding every document.
//
// Like the range index it is never authority and never decides a match. It
// only PRUNES: a pruned document holds no element of some name a step up to
// the first predicated step needs, so that step selects nothing in it, no
// later step or predicate is evaluated over it, and it can answer neither a
// row nor an error. Every candidate runs the unchanged evaluation, in
// doc_order, so the relation is the scan's, row for row.
//
// Maintenance is the range index's: a fold over the store's append order
// (doc_order); a prefix that no longer matches (a delete, a reorder) rebuilds
// from the documents. Opt-in per store: the `name-index` open-opt (true) or a
// daemon mount's `name-index=true`.

@[heap]
struct NameIndex {
mut:
	postings  map[string][]int // element name -> doc_order positions, ascending
	built_len int              // doc_order prefix folded in
	first     string           // prefix witness: doc_order[0] at the last fold
	last      string           // prefix witness: doc_order[built_len-1]
	// the last scan's accounting: whether the index pruned it, the names it
	// intersected, and how many documents it decoded (the witness the tests read)
	last_pruned     bool
	last_names      []string
	last_candidates int
	// the leaf projection (store.md §6.5a): per name, the leaf elements of
	// that name each indexed document holds, so a `//NAME` query answers its
	// rows without decoding the documents; the last scan's rows answered so
	last_projected int
	last_decoded   int
	proj           map[string]&NameProj
	// cx-platform-store#117: a live key's root was replaced since the last fold (store_name_
	// index_replaced) — the postings and the projection are void, and the next refresh
	// rebuilds; rebuilds counts those rebuilds (the tests read it)
	replaced bool
	rebuilds int
}

// NameProj is one name's leaf projection, aligned with the name's postings:
// the rows of posting i are vals[seq[start[i]]] … vals[seq[start[i+1]-1]],
// in document order; a seq entry -1 means that document holds an element of
// the name that is not a leaf, and is decoded instead. Equal leaves share one
// value; a name whose distinct leaves pass name_proj_max_values keeps no
// projection (off), and its queries decode as before.
@[heap]
struct NameProj {
mut:
	off   bool
	vals  []cx.Node
	ids   map[string]int
	start []int = [0]
	seq   []int
}

const name_proj_max_values = 4096

// store_name_index_apply turns the index on for the store an open just
// answered (the open-opt and the daemon mount share it). `on` is the opt's
// value: true / false; anything else refuses the open by name (CXER0108).
fn store_name_index_apply(handle cx.Node, on string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	match on.trim_space() {
		'true' {
			if ms.name_ix == unsafe { nil } {
				ms.name_ix = &NameIndex{}
			}
		}
		'false', '' {}
		else {
			return code.mk_err('cx-err:CXER0108', 'E_ARG: name-index: true or false — got `${on}`')
		}
	}
	return none
}

// add_doc records the element names of the document `doc` at `pos`, and
// for each name its elements in document order for the leaf projection.
fn (mut ix NameIndex) add_doc(pos int, doc cx.Node) {
	mut seen := map[string][]cx.Node{}
	name_index_collect(doc, mut seen)
	for name, els in seen {
		if name !in ix.postings {
			ix.postings[name] = []int{}
		}
		ix.postings[name] << pos
		mut pj := ix.proj[name] or {
			p := &NameProj{}
			ix.proj[name] = p
			p
		}
		if !pj.off {
			pj.add(els)
		}
	}
}

// name_index_collect gathers each named element under `n` (itself included),
// by name, in document order.
fn name_index_collect(n cx.Node, mut seen map[string][]cx.Node) {
	if !n.is_element() {
		return
	}
	e := n.element()
	if e.name != '' {
		if e.name in seen {
			unsafe {
				seen[e.name] << n
			}
		} else {
			seen[e.name] = [n]
		}
	}
	for it in e.items {
		name_index_collect(it, mut seen)
	}
}

// add appends one document's elements of the name: a leaf (no element among
// its items) as its value's number, anything else as -1.
fn (mut pj NameProj) add(els []cx.Node) {
	for el in els {
		if el.element().items.any(it.is_element()) {
			pj.seq << -1
			continue
		}
		key := code.render_canonical(el)
		id := pj.ids[key] or {
			if pj.vals.len >= name_proj_max_values {
				pj.off = true
				pj.vals = []cx.Node{}
				pj.ids = map[string]int{}
				pj.start = []int{}
				pj.seq = []int{}
				return
			}
			pj.vals << el
			pj.ids[key] = pj.vals.len - 1
			pj.vals.len - 1
		}
		pj.seq << id
	}
	pj.start << pj.seq.len
}

// fold indexes `tail`, the doc_order keys from position `base` on (the
// append tail, or the whole order from 0); positions ascend because the tail
// is folded in order.
fn (mut ix NameIndex) fold(ms &MemStore, tail []string, base int) ! {
	for i, h in tail {
		if store_root_is_blob(ms, h) {
			continue // F1': opaque documents carry no queryable structure
		}
		ix.add_doc(base + i, store_doc_node(ms, h)!)
	}
	ix.built_len = base + tail.len
	if base == 0 {
		ix.first = if tail.len > 0 { tail[0] } else { '' }
	}
	if tail.len > 0 {
		ix.last = tail[tail.len - 1]
	} else if base == 0 {
		ix.last = ''
	}
}

// refresh brings the index up to the store's current doc_order: the append
// tail is folded in; a prefix that no longer matches rebuilds. The prefix
// witness reads two keys by position, so an intact index costs no pass over
// the order.
fn (mut ix NameIndex) refresh(ms &MemStore) ! {
	n := store_root_count(ms)
	intact := !ix.replaced && ix.built_len <= n && (ix.built_len == 0
		|| store_root_keys_at(ms, [0, ix.built_len - 1]) == [ix.first, ix.last])
	if !intact {
		ix.replaced = false
		ix.rebuilds++
		ix.postings = map[string][]int{}
		ix.proj = map[string]&NameProj{}
		ix.built_len = 0
		ix.fold(ms, store_root_keys(ms), 0)!
		return
	}
	if ix.built_len < n {
		ix.fold(ms, store_root_tail(ms, ix.built_len, n), ix.built_len)!
	}
}

// store_name_index_replaced — store_root_replaced (cx-platform-store#117): the document at
// `key` changed in place, which the postings and the leaf projection cannot see (their
// witness is the order's keys): both are void, and the next refresh rebuilds them from the
// documents. The write folds nothing.
fn store_name_index_replaced(mut ms MemStore, key string) {
	if ms.name_ix == unsafe { nil } {
		return
	}
	mut ix := unsafe { ms.name_ix }
	if ix.built_len > 0 {
		ix.replaced = true
	}
}

// store_name_steps answers the element names a document must hold for the
// compiled path `q` to select anything in it: the name tests of the steps up
// to and including the first step that carries a predicate (a predicate is
// evaluated only over the nodes its step selects, so a document missing an
// earlier name never reaches it). A step counts only when it can select
// nothing but elements of its name — a bare name test (no wildcard, no
// namespace test, no kind test) on an element axis; the attribute axis and
// every other test contribute no name. Empty when the path names none.
fn store_name_steps(q &StorePathQuery) []string {
	body := q.body
	if body !is cx.ProgramPathExpr {
		return []string{}
	}
	pe := body as cx.ProgramPathExpr
	mut names := []string{}
	for st in pe.steps {
		if st.axis != .attribute && st.kind_test == .none && st.ns_kind == .none
			&& st.name != '' && st.name != '*' && !st.name.contains(':') && st.name !in names {
			names << st.name
		}
		if st.predicates.len > 0 {
			for nm in store_name_pred_names(st.predicates[0]) {
				if nm !in names {
					names << nm
				}
			}
			break
		}
	}
	return names
}

// store_name_pred_names answers the element names the first predicate of the
// first predicated step needs for a node to pass it: the predicate
// `[OP $_/a/b… LITERAL]` (or `[OP LITERAL $_/a/b…]`), OP a comparison, the
// literal a string or a number, needs `a` and `b`. In a document holding no
// `a` the bound path is absence for every node the step selects, and a
// comparison with one absent operand is false — never satisfied, never an
// error (code.md, the absence rule) — so the document answers no row and no
// error. Only the FIRST predicate: a later one runs after an earlier one,
// which may raise in a document the name would prune. The names are the
// bound path's leading child steps (bare name tests), up to and including
// the first step that carries a filter; any other step ends them.
fn store_name_pred_names(p cx.ProgramPathPredicate) []string {
	if p.kind != .expr {
		return []string{}
	}
	body := p.body or { return []string{} }
	op, args := store_rw_op_form(body) or { return []string{} }
	if op !in ['=', '!=', '<', '<=', '>', '>='] || args.len != 2 {
		return []string{}
	}
	mut bound := args[0]
	if _ := store_rw_literal_of(args[1]) {
	} else if _ := store_rw_literal_of(args[0]) {
		bound = args[1]
	} else {
		return []string{}
	}
	if bound !is cx.ProgramBinding {
		return []string{}
	}
	b := bound as cx.ProgramBinding
	if b.name.trim_left('$') != '_' || b.type_test() != '' || b.is_rest() {
		return []string{}
	}
	mut names := []string{}
	for st in b.path() {
		if st.kind != .child || st.computed_name != '' || st.name_kind != '' || st.kind_test != .none
			|| st.name == '' || st.name == '*' || st.name.contains(':') {
			break
		}
		names << st.name
		if st.predicates.len > 0 {
			break
		}
	}
	return names
}

// store_name_plan answers the doc_order positions a scan of `q` must visit —
// (positions, names, true), or (_, _, false) when the store has no name index
// or the path names no element. Positions ascend, so the scan keeps doc_order.
fn store_name_plan(ms &MemStore, q &StorePathQuery) !([]int, []string, bool) {
	if ms.name_ix == unsafe { nil } {
		return []int{}, []string{}, false
	}
	names := store_name_steps(q)
	if names.len == 0 {
		return []int{}, []string{}, false
	}
	mut ix := unsafe { ms.name_ix }
	ix.refresh(ms)!
	// the rarest name's postings first, each further name intersected
	mut lists := [][]int{}
	for nm in names {
		lists << name_index_union(ix.postings[nm] or { []int{} }, ix.postings[name_index_slot_prefix + nm] or {
			[]int{}
		})
	}
	lists.sort(a.len < b.len)
	mut cur := lists[0].clone()
	for li in 1 .. lists.len {
		cur = name_index_intersect(cur, lists[li])
		if cur.len == 0 {
			break
		}
	}
	return cur, names, true
}

// store_name_projection answers the name whose leaf projection answers `q`
// whole, with that projection: `q` is the one step `//NAME` (a bare name test,
// no predicate, no attribute tail), the index holds a projection of NAME that
// is on, and no document holds the labeled slot `:NAME` (whose element the
// projection does not hold). The index is current: store_name_plan refreshed
// it for the same query. (A labeled slot's element is the projection's
// only if the evaluator's descendant step reads it, so a store holding one
// keeps the decode.)
fn store_name_projection(ms &MemStore, q &StorePathQuery) ?(string, &NameProj) {
	if ms.name_ix == unsafe { nil } || q.attr_tail || q.body !is cx.ProgramPathExpr {
		return none
	}
	pe := q.body as cx.ProgramPathExpr
	if pe.leading != .descendant || pe.steps.len != 1 {
		return none
	}
	st := pe.steps[0]
	if st.axis != .descendant_or_self || st.axis_explicit || st.kind_test != .none || st.ns_kind != .none
		|| st.predicates.len > 0 || st.name == '' || st.name == '*' || st.name.contains(':') {
		return none
	}
	ix := unsafe { ms.name_ix }
	if (ix.postings[name_index_slot_prefix + st.name] or { []int{} }).len > 0 {
		return none
	}
	pj := ix.proj[st.name] or { return none }
	if pj.off || pj.start.len != (ix.postings[st.name] or { []int{} }).len + 1 {
		return none
	}
	return st.name, pj
}

// store_name_value_test answers (NAME, ATTR, TEXT) when the first predicate
// of the path's first predicated step is `[= $_/NAME/@ATTR 'TEXT']`, or
// (NAME, '', TEXT) for `[= $_/NAME 'TEXT']` (either operand order): the value
// prune's shapes (store.md §6.5a). The step itself
// must be one store_name_steps counts, so its names already prune.
fn store_name_value_test(q &StorePathQuery) ?(string, string, string) {
	if q.body !is cx.ProgramPathExpr {
		return none
	}
	pe := q.body as cx.ProgramPathExpr
	for st in pe.steps {
		if st.predicates.len == 0 {
			continue
		}
		if st.axis == .attribute || st.kind_test != .none || st.ns_kind != .none || st.name == ''
			|| st.name == '*' || st.name.contains(':') {
			return none
		}
		p := st.predicates[0]
		if p.kind != .expr {
			return none
		}
		body := p.body or { return none }
		op, args := store_rw_op_form(body) or { return none }
		if op != '=' || args.len != 2 {
			return none
		}
		mut bound := args[0]
		mut lit := args[1]
		if args[0] is cx.ProgramLiteral {
			bound = args[1]
			lit = args[0]
		}
		if lit !is cx.ProgramLiteral || bound !is cx.ProgramBinding {
			return none
		}
		l := lit as cx.ProgramLiteral
		if l.kind != .string_lit {
			return none
		}
		b := bound as cx.ProgramBinding
		if b.name.trim_left('$') != '_' || b.type_test() != '' || b.is_rest() || b.path().len !in [1, 2] {
			return none
		}
		s0 := b.path()[0]
		if s0.kind != .child || s0.computed_name != '' || s0.name_kind != '' || s0.kind_test != .none
			|| s0.predicates.len > 0 || s0.name == '' || s0.name == '*' || s0.name.contains(':') {
			return none
		}
		if b.path().len == 1 {
			// `[= $_/NAME 'TEXT']`: NAME's own text (cx-platform-store#62); ATTR ''
			return s0.name, '', l.str_val()
		}
		s1 := b.path()[1]
		if s1.kind != .attr || s1.computed_name != '' || s1.name_kind != '' || s1.kind_test != .none
			|| s1.predicates.len > 0 || s1.name == '' || s1.name == '*' || s1.name.contains(':') {
			return none
		}
		return s0.name, s1.name, l.str_val()
	}
	return none
}

// store_name_attr_may_equal: whether the leaf `v`'s attribute `attr` may
// equal the string `text` under `=` — false only when it is absent or an
// untyped string attribute of another text; anything else (typed, a
// reference, namespaced) may. With `attr` '' it is the leaf's own text
// (store_name_text_may_equal).
fn store_name_attr_may_equal(v cx.Node, attr string, text string) bool {
	if attr == '' {
		return store_name_text_may_equal(v, text)
	}
	for a in v.element().attrs {
		if a.name == attr {
			if a.is_ref || a.has_dtype || a.meta != unsafe { nil } || a.value.vkind != .string_kind
				|| a.value.big || a.value.dec {
				return true
			}
			return cx.scalar_value_str_public(a.value) == text
		}
	}
	return false
}

// store_name_text_may_equal: whether the leaf `v` may equal the string `text`
// under `=` (store.md §6.5a, `[= $_/NAME 'TEXT']`; cx-platform-store#62) —
// false only when `v` carries no ascription and holds exactly one item, a
// text or an untyped string scalar, whose text differs from `text` with the
// surrounding whitespace of both set aside (so no spelling the evaluator may
// equate is pruned); anything else — no item, two items, an element, a
// number, a typed or ascribed value — may.
fn store_name_text_may_equal(v cx.Node, text string) bool {
	el := v.element()
	if el.meta != unsafe { nil } || el.items.len != 1 {
		return true
	}
	it := el.items[0]
	mut got := ''
	if it.is_text_node() {
		got = it.text_node().value
	} else if it.is_scalar_node() {
		sn := it.scalar_node()
		if sn.data_type != .string_type || sn.value.dec || sn.value.big || sn.value.vkind != .string_kind {
			return true
		}
		got = cx.scalar_value_str_public(sn.value)
	} else {
		return true
	}
	return got.trim_space() == text.trim_space()
}

// store_name_value_prune keeps the positions of `npos` (ascending, each
// holding NAME) whose document may pass `[= $_/NAME/@ATTR 'TEXT']`: it drops
// a document whose NAME elements are all leaves of the projection, none with
// an ATTR that may equal TEXT (store.md §6.5a, the value prune). With no
// projection of NAME, or a labeled slot `:NAME` in the store, it keeps all.
fn store_name_value_prune(ms &MemStore, npos []int, name string, attr string, text string) []int {
	ix := unsafe { ms.name_ix }
	if (ix.postings[name_index_slot_prefix + name] or { []int{} }).len > 0 {
		return npos
	}
	pj := ix.proj[name] or { return npos }
	post := ix.postings[name] or { return npos }
	if pj.off || pj.start.len != post.len + 1 {
		return npos
	}
	mut may := []bool{len: pj.vals.len}
	for i, v in pj.vals {
		may[i] = store_name_attr_may_equal(v, attr, text)
	}
	mut out := []int{cap: npos.len}
	mut j := 0
	for p in npos {
		for j < post.len && post[j] < p {
			j++
		}
		if j >= post.len || post[j] != p {
			out << p
			continue
		}
		mut keep := false
		for si in pj.start[j] .. pj.start[j + 1] {
			id := pj.seq[si]
			if id < 0 || may[id] {
				keep = true
				break
			}
		}
		if keep {
			out << p
		}
	}
	return out
}

// a labeled slot `:name` is stored as the element `__cx_slot:name`, and the
// evaluator's `$x/name` reads it when `$x` has no child `name` (eval.v's
// slot fallback), so a name's documents are those holding either element.
const name_index_slot_prefix = '__cx_slot:'

// name_index_union: the positions in either ascending list, ascending.
fn name_index_union(a []int, b []int) []int {
	if b.len == 0 {
		return a.clone()
	}
	mut out := []int{cap: a.len + b.len}
	mut i := 0
	mut j := 0
	for i < a.len || j < b.len {
		if j >= b.len || (i < a.len && a[i] < b[j]) {
			out << a[i]
			i++
		} else if i >= a.len || b[j] < a[i] {
			out << b[j]
			j++
		} else {
			out << a[i]
			i++
			j++
		}
	}
	return out
}

// name_index_intersect: the positions in both ascending lists, ascending.
fn name_index_intersect(a []int, b []int) []int {
	mut out := []int{cap: if a.len < b.len { a.len } else { b.len }}
	mut i := 0
	mut j := 0
	for i < a.len && j < b.len {
		if a[i] == b[j] {
			out << a[i]
			i++
			j++
		} else if a[i] < b[j] {
			i++
		} else {
			j++
		}
	}
	return out
}

// name_index_intersect_set keeps the positions of `a` that are in `b`
// (the range seek's candidate set), ascending.
fn name_index_intersect_set(a []int, b []int) []int {
	mut m := map[int]bool{}
	for p in b {
		m[p] = true
	}
	return a.filter(it in m)
}

// store_name_explain reports, for each generator `[in $x [$store:source H
// "PATH"]]` whose path the name index prunes, an applied entry
// [applied kind=name-index detail='$x: PATH needs a, b'] (explain-query,
// store.md §6.5a).
fn store_name_explain(ms &MemStore, comp cx.ProgramForComp, mut report code.PlanarRewriteReport) {
	if ms.name_ix == unsafe { nil } {
		return
	}
	for g in comp.clauses {
		if g.kind != .generator {
			continue
		}
		src := g.source or { continue }
		if src !is cx.ProgramCall {
			continue
		}
		call := src as cx.ProgramCall
		if call.name != 'store:source' || call.args().len < 2 || call.args()[1] !is cx.ProgramLiteral {
			continue
		}
		lit := call.args()[1] as cx.ProgramLiteral
		if lit.kind != .string_lit {
			continue
		}
		q := store_path_compile(lit.str_val()) or { continue }
		names := store_name_steps(&q)
		if names.len == 0 {
			continue
		}
		report.applied << code.PlanarRewriteEntry{
			kind:   'name-index'
			detail: '\$${g.bind.trim_left('$')}: ${lit.str_val()} needs ${names.join(', ')}'
		}
	}
}
