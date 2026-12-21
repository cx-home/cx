module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_range_rewrite_test.v — store.md §6.5 (cx-platform-store#42): a
// comprehension's `[where]` and a SQL WHERE over an indexed attribute seek the
// range index — the generator's path narrowed to PATH[OP $_@attr LITERAL],
// the rows the scan's, row for row; explain-query names the rewrite. The
// witness is the index set's own accounting (last_seek, last_candidates).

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

fn rrw_open(url string, decl string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if decl != '' {
		if e := store_range_apply(h, decl) {
			panic('declare: ${render_canonical(e)}')
		}
	}
	return h
}

fn rrw_quote(src string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'cx:expr'
		items: [cx.mk_string(src)]
	})
}

fn rrw_query(h cx.Node, src string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-query', [h, rrw_quote(src)], mut env) or { panic('query') }
	return render_canonical(r)
}

fn rrw_sql(h cx.Node, q string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(q)], mut env) or { panic("sql") }
	return render_canonical(r)
}

fn rrw_explain(h cx.Node, q cx.Node) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-explain-query', [h, q], mut env) or { panic('explain') }
	return render_canonical(r)
}

// rrw_reset clears the witness before a query, so a query that never reaches
// the scan (a short-circuiting executor) cannot read the previous query's seek.
fn rrw_reset(h cx.Node) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.range_ix != unsafe { nil } {
		mut set := unsafe { ms.range_ix }
		set.last_seek = false
		set.last_candidates = -1
	}
}

fn rrw_witness(h cx.Node) (bool, int) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.range_ix == unsafe { nil } {
		return false, -1
	}
	return ms.range_ix.last_seek, ms.range_ix.last_candidates
}

const rrw_docs = ['[order id=1 [line qty=2 price=10.0]]', '[order id=2 [line qty=4 price=9.5]]',
	'[order id=3 [line qty=1 price=12] [line qty=7 price=3000000000]]', '[order id=4 [line qty=3]]',
	'[order id=5 [line qty=5 price=-7.25] [note price=1]]', '[order id=6 [line qty=6 price=9.50]]']

// (comprehension, rewritten?, candidates when rewritten)
const rrw_cases = [
	['[?for [in \$l [\$store:source \$s "//line"]] [where [> \$l@price 9.6]] [yield \$l]]', 'yes', '2'],
	['[?for [in \$l [\$store:source \$s "//line"]] [where [< 9.6 \$l@price]] [yield \$l]]', 'yes', '2'],
	['[?for [in \$l [\$store:source \$s "//line"]] [where [= \$l@price 9.5]] [yield \$l@qty]]', 'yes', '2'],
	['[?for [in \$l [\$store:source \$s "//line"]] [where [<= \$l@price 9.5]] [yield \$l]]', 'yes', '3'],
	['[?for [in \$l [\$store:source \$s "//line"]] [where [>= \$l@price 12]] [yield \$l]]', 'yes', '1'],
	['[?for [in \$l [\$store:source \$s "//line"]] [where [and [> \$l@price 1] [< \$l@qty 7]]] [yield \$l]]', 'yes', '4'],
	['[?for [in \$l [\$store:source \$s "//line"]] [= \$q \$l@qty] [where [> \$l@price 9.6]] [yield \$q]]', 'yes', '2'],
	// a [take] counts yields, so the L96 placement hoists the [where] above it:
	// every row of the generator then reaches it, and it seeks
	['[?for [in \$l [\$store:source \$s "//line"]] [take 2] [where [> \$l@price 9.6]] [yield \$l]]', 'yes', '2'],
	// not rewritten: an or, another path, no index on the attribute
	['[?for [in \$l [\$store:source \$s "//line"]] [where [or [> \$l@price 9.6] [= \$l@qty 3]]] [yield \$l]]', 'no', ''],
	['[?for [in \$l [\$store:source \$s "//note"]] [where [> \$l@price 0]] [yield \$l]]', 'no', ''],
	['[?for [in \$l [\$store:source \$s "//line"]] [where [> \$l@qty 3]] [yield \$l]]', 'no', ''],
]

fn test_a_comprehension_where_seeks_the_range_index_with_the_scans_rows() {
	plain := rrw_open('mem://rrw-plain', '')
	ix := rrw_open('mem://rrw-ix', '//line/@price')
	for d in rrw_docs {
		store_stdlib_builtin_inner('store-put-doc-text', [plain, store_str(d)]) or { panic('put') }
		store_stdlib_builtin_inner('store-put-doc-text', [ix, store_str(d)]) or { panic('put') }
	}
	for c in rrw_cases {
		want := rrw_query(plain, c[0])
		rrw_reset(ix)
		got := rrw_query(ix, c[0])
		assert got == want, 'indexed ≡ naive for `${c[0]}`:\n  indexed ${got}\n  naive   ${want}'
		assert !got.contains('cx-err:'), '`${c[0]}` answers rows: ${got}'
		seek, n := rrw_witness(ix)
		ex := rrw_explain(ix, rrw_quote(c[0]))
		if c[1] == 'yes' {
			assert seek && n == c[2].int(), '`${c[0]}` seeks ${c[2]} candidates, got ${seek} ${n}'
			assert ex.contains("kind=range-seek"), '`${c[0]}`: explain-query names the rewrite: ${ex}'
		} else {
			assert !seek, '`${c[0]}` is the scan'
			assert !ex.contains('range-seek'), '`${c[0]}`: no rewrite reported: ${ex}'
		}
	}
	// a store with no index reports no rewrite
	assert !rrw_explain(plain, rrw_quote(rrw_cases[0][0])).contains('range-seek')
}

const rrw_sql_cases = [
	['SELECT * FROM line WHERE price > 9.6', '2'],
	['SELECT qty FROM line WHERE price = 9.5', '2'],
	['SELECT qty FROM line l WHERE 9.6 < l.price', '2'],
	['SELECT * FROM line WHERE price <= 9.5 AND qty < 6', '3'],
	['SELECT COUNT(*) AS n FROM line WHERE price >= 12', '1'],
]

fn test_a_sql_where_seeks_the_range_index_and_explain_query_names_it() {
	plain := rrw_open('mem://rrw-splain', '')
	ix := rrw_open('mem://rrw-six', '//line/@price')
	for d in rrw_docs {
		store_stdlib_builtin_inner('store-put-doc-text', [plain, store_str(d)]) or { panic('put') }
		store_stdlib_builtin_inner('store-put-doc-text', [ix, store_str(d)]) or { panic('put') }
	}
	for c in rrw_sql_cases {
		want := rrw_sql(plain, c[0])
		rrw_reset(ix)
		got := rrw_sql(ix, c[0])
		assert got == want, 'indexed ≡ naive for `${c[0]}`:\n  indexed ${got}\n  naive   ${want}'
		assert !got.contains('cx-err:'), '`${c[0]}` answers rows: ${got}'
		seek, n := rrw_witness(ix)
		assert seek && n == c[1].int(), '`${c[0]}` seeks ${c[1]} candidates, got ${seek} ${n}'
		ex := rrw_explain(ix, cx.mk_string(c[0]))
		assert ex.contains('kind=range-seek'), '`${c[0]}`: explain-query names the rewrite: ${ex}'
	}
}
