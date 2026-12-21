module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_columns_test.v — store.md §6.2 `[$store:columns S PATH NAMES]`
// (cx-platform-store#93, the scan contract): one record for each element
// `[$store:source S PATH]` answers, in its order, one field for each name
// the element carries as an attribute — the attribute's typed value. The
// answer is a shaped record list (typed columns), so a comprehension over
// it runs on the column engine; an element that lacks an attribute reads
// the field absent; no value is coerced.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn sc_open(url string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	return h
}

fn sc_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or { panic('put: ${err}') }
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return store_arg_str(r) or { '' }
}

fn sc_names(names []string) cx.Node {
	return cx.mk_array_packed(names.map(store_str(it)))
}

fn sc_columns(h cx.Node, path string, names []string) cx.Node {
	return store_stdlib_builtin_inner('store-columns', [h, store_str(path), sc_names(names)]) or {
		panic('columns: ${err}')
	}
}

// the contract's other side, built from the rows `$store:source` answers: for
// each element the record of the named attributes it carries, as the
// evaluator reads `$e@name` (the attribute's typed value)
fn sc_expect(h cx.Node, path string, names []string) []string {
	r := store_stdlib_builtin_inner('store-source', [h, store_str(path)]) or { panic('source: ${err}') }
	assert !is_err_value(r), 'source: ${render_canonical(r)}'
	mut out := []string{}
	for it in store_seq_items(r) {
		assert it.is_element()
		el := it.element()
		mut es := []cx.MapEntry{}
		for n in names {
			for a in el.attrs {
				if a.name == n {
					es << cx.mk_entry(n, cx.mk_scalar_node(store_attr_scalar(a)))
					break
				}
			}
		}
		out << render_canonical(cx.mk_map(es))
	}
	return out
}

fn sc_records(v cx.Node) []string {
	assert !is_err_value(v), 'columns: ${render_canonical(v)}'
	l := v.shaped_record_list() or {
		// an empty answer is an ordinary empty list
		assert store_seq_items(v).len == 0 || (v.is_element() && v.element().items.len == 0), 'not a shaped record list: ${render_canonical(v)}'
		return []string{}
	}
	return l.records().map(render_canonical(it))
}

// the answer is a shaped record list whose records are `$store:source`'s
// elements read attribute by attribute, in its order
fn test_columns_equal_the_source_rows() {
	h := sc_open('mem://sc-eq')
	for i in 1 .. 201 {
		sc_put(h, '[orders id=${i} customer_id=${i % 7 + 1} sku="SKU-${i % 13}" qty=${i % 5 + 1} total=${(i % 5 + 1) * 100} paid=${i % 4 != 0}]')
	}
	for i in 1 .. 8 {
		sc_put(h, '[customers id=${i} name="c${i}" city="city${i % 3}"]')
	}
	names := ['id', 'customer_id', 'total', 'paid', 'sku']
	v := sc_columns(h, '//orders', names)
	assert v.shaped_record_list() != none, 'the answer must be a shaped record list (typed columns)'
	got := sc_records(v)
	want := sc_expect(h, '//orders', names)
	assert got.len == 200
	assert got == want
	// only the named attributes are read, in the order asked
	c := sc_records(sc_columns(h, '//customers', ['name', 'id']))
	assert c == sc_expect(h, '//customers', ['name', 'id'])
	assert c[0] == render_canonical(cx.mk_map([cx.mk_entry('name', store_str('c1')), cx.mk_entry('id', store_int(1))]))
}

// NULL is absence: an element that lacks an attribute reads the field absent
// (the record has no such key); a name no element carries is in no record
fn test_columns_absent_attribute_is_an_absent_field() {
	h := sc_open('mem://sc-absent')
	sc_put(h, '[item id=1 note="a"]')
	sc_put(h, '[item id=2]')
	sc_put(h, '[item note="c"]')
	sc_put(h, '[item id=4 note="d" extra=true]')
	names := ['id', 'note', 'nowhere']
	got := sc_records(sc_columns(h, '//item', names))
	assert got == sc_expect(h, '//item', names)
	assert got.len == 4
	assert got[1] == render_canonical(cx.mk_map([cx.mk_entry('id', store_int(2))]))
	assert got[2] == render_canonical(cx.mk_map([cx.mk_entry('note', store_str('c'))]))
}

// no coercion: an attribute whose values differ in kind keeps each value's
// own kind (the comparisons over it stay type-strict)
fn test_columns_keep_each_value_kind() {
	h := sc_open('mem://sc-kinds')
	sc_put(h, '[m v=1 k=:open]')
	sc_put(h, '[m v="1" k=:held]')
	sc_put(h, '[m v=1.5 k=:open]')
	sc_put(h, '[m v=true k=:open]')
	names := ['v', 'k']
	got := sc_records(sc_columns(h, '//m', names))
	assert got == sc_expect(h, '//m', names)
	assert got.len == 4
}

// every element PATH reaches is a row: nested elements and several a
// document, in document order; a deleted document's rows are gone
fn test_columns_nested_rows_and_deletes() {
	h := sc_open('mem://sc-nested')
	sc_put(h, '[batch [line n=1 q=2] [group [line n=2 q=3]] [line n=3]]')
	k := sc_put(h, '[batch [line n=4 q=9]]')
	sc_put(h, '[other [line n=5 q=1]]')
	names := ['n', 'q']
	got := sc_records(sc_columns(h, '//line', names))
	assert got == sc_expect(h, '//line', names)
	assert got.len == 5
	d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(k)]) or { panic('delete: ${err}') }
	assert !is_err_value(d), 'delete: ${render_canonical(d)}'
	got2 := sc_records(sc_columns(h, '//line', names))
	assert got2 == sc_expect(h, '//line', names)
	assert got2.len == 4
	// nothing reached: an empty list, not an error
	assert sc_records(sc_columns(h, '//nothing', names)).len == 0
}

// a path that reaches something other than elements has no attributes to
// read: refused by name, never an empty answer
fn test_columns_refuses_a_path_that_reaches_no_element() {
	h := sc_open('mem://sc-refuse')
	sc_put(h, '[item id=1 note="a"]')
	r := sc_columns(h, '//item/@id', ['id'])
	assert is_err_value(r), 'want a refusal, got ${render_canonical(r)}'
	assert render_canonical(r).contains('CXER5012')
	// the names are strings
	r2 := store_stdlib_builtin_inner('store-columns', [h, store_str('//item'), store_int(3)]) or {
		cx.mk_null()
	}
	assert is_err_value(r2), 'want a refusal, got ${render_canonical(r2)}'
}

// more rows than one chunk holds (65,536): the list spans chunks, same rows
fn test_columns_span_chunks() {
	h := sc_open('mem://sc-chunks')
	mut docs := []string{cap: 70}
	for d in 0 .. 70 {
		mut s := '[pack'
		for i in 0 .. 1000 {
			s += ' [cell i=${d * 1000 + i} even=${i % 2 == 0}]'
		}
		docs << s + ']'
	}
	for t in docs {
		sc_put(h, t)
	}
	v := sc_columns(h, '//cell', ['i', 'even'])
	l := v.shaped_record_list() or { panic('not a shaped record list') }
	assert l.len() == 70000
	assert l.chunks.len >= 2
	got := sc_records(v)
	assert got[69999] == render_canonical(cx.mk_map([cx.mk_entry('i', store_int(69999)), cx.mk_entry('even', cx.mk_scalar(.bool_type, cx.sv_of(false)))]))
}
