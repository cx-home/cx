module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_sql_columns_test.v — store.md §6.6 (cx-platform-store#93, slice 2 of
// the design posted as issuecomment-7329444341): a planar query whose
// generator or [join] reads [$store:source H "PATH"] and uses its variable
// ONLY as `$v@name` runs over [$store:columns H "PATH" [names…]] — a shaped
// record list the column engine takes — with `$v@name` read as `$v.name`.
// Anything else (the row used whole, a name read inside a string, a path that
// is not a plain name) keeps $store:source and the walker, and
// $store:explain-query names each decision.
//
// The guard is a differential: every statement answers the SAME rows in the
// SAME order on three arms — (a) the column scan off (today's $store:source
// path), (b) the column scan with the fused engine, (c) the column scan with
// the fused engine forced off (the walker over the records). The sample
// carries absent attributes (SQL NULL), mixed kinds in one column and
// non-unique join keys, so NULL-is-absence and the type-strict comparisons
// are read, not assumed.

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

fn sqc_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

// 60 customers (every 9th has no city), 40 products (one float price),
// 600 orders (every 13th has no total; customer ids repeat — a non-unique
// probe side; every 50th names a customer that does not exist)
fn sqc_sample(url string) cx.Node {
	return sqc_sample_of(url, false)
}

// dense: every customer has a city and every order a total (no element lacks a column)
fn sqc_sample_of(url string, dense bool) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	cities := ['Boston', 'Denver', 'Austin', 'Seattle', 'New York', 'Miami']
	for i in 1 .. 61 {
		city := if i % 9 == 0 && !dense { '' } else { ' city="${cities[(i * 7) % 6]}"' }
		sqc_put(h, '[customers id=${i} name="c${i}"${city} vip=${i % 7 == 0}]')
	}
	for k in 1 .. 41 {
		price := if k == 17 { '1999.5' } else { '${((k * 13) % 90) * 100 + 999}' }
		sqc_put(h, '[products sku="SKU-${1000 + k}" name="p${k}" price=${price}]')
	}
	regions := ['east', 'west', 'north', 'south']
	for i in 1 .. 601 {
		k := ((i * 11) % 40) + 1
		cust := if i % 50 == 0 { 999 } else { ((i * 7) % 60) + 1 }
		total := if i % 13 == 0 && !dense { '' } else { ' total=${(i * 37) % 5000}' }
		sqc_put(h,
			'[orders id=${i} customer_id=${cust} sku="SKU-${1000 + k}" qty=${(i % 5) + 1}${total} paid=${i % 4 != 0} region="${regions[i % 4]}"]')
	}
	return h
}

const sqc_statements = [
	// the four statements of the issue
	'SELECT o.id, c.name, o.total FROM orders o JOIN customers c ON c.id = o.customer_id ORDER BY o.total DESC, o.id LIMIT 3',
	'SELECT o.id, p.name, o.qty FROM orders o JOIN products p ON p.sku = o.sku ORDER BY o.id LIMIT 3',
	'SELECT o.id, c.name AS customer, p.name AS product, o.qty, o.total FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.sku = o.sku WHERE o.paid = true ORDER BY o.total DESC LIMIT 10',
	'SELECT c.city, count(*) AS n, sum(o.total) AS revenue FROM orders o JOIN customers c ON c.id = o.customer_id GROUP BY c.city',
	// NULL is absence: a group over an absent key, a sum over absent values, a filter on one
	'SELECT o.region, count(*) AS n, sum(o.total) AS t, min(o.total) AS lo, max(o.total) AS hi FROM orders o GROUP BY o.region ORDER BY o.region',
	'SELECT o.id, o.total FROM orders o WHERE o.total > 4900 ORDER BY o.id',
	// type-strict: an int column holding one float, compared to an int
	'SELECT p.sku, p.price FROM products p WHERE p.price > 9000 ORDER BY p.sku',
	// a source no attribute of which is read: the rows are counted off a column scan
	'SELECT count(*) AS n FROM orders',
	// one table, no join, filter + order + limit
	"SELECT o.id, o.qty FROM orders o WHERE o.region = 'east' AND o.paid = false ORDER BY o.qty DESC, o.id LIMIT 7",
	// the row used whole: declined, the walker over $store:source
	'SELECT * FROM customers c WHERE c.vip = true ORDER BY c.id',
]

fn sqc_run(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		panic('sql: ${err}')
	}
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

// the three arms of one statement: (scan off, scan + fused, scan + walker)
fn sqc_arms(h cx.Node, sq string) (string, string, string) {
	g_store_colscan_off = true
	a := sqc_run(h, sq)
	g_store_colscan_off = false
	b := sqc_run(h, sq)
	g_fused_force_off = true
	c := sqc_run(h, sq)
	g_fused_force_off = false
	return a, b, c
}

fn test_every_statement_answers_the_same_rows_on_the_three_arms() {
	h := sqc_sample('mem://sqc-arms')
	for sq in sqc_statements {
		a, b, c := sqc_arms(h, sq)
		assert a.len > 4, '${sq}: no rows: ${a}'
		assert b == a, 'column scan + fused differs from the source path\n${sq}\nsource: ${a}\nfused:  ${b}'
		assert c == a, 'column scan + walker differs from the source path\n${sq}\nsource: ${a}\nwalker: ${c}'
	}
}

// the issue's q4 (a keyed join + GROUP BY + aggregates) runs on the column
// engine once its sources are columns; on $store:source it cannot
fn test_q4_runs_on_the_column_engine() {
	h := sqc_sample_of('mem://sqc-q4', true)
	q4 := sqc_statements[3]
	g_store_colscan_off = true
	r0 := g_fused_runs
	a := sqc_run(h, q4)
	assert g_fused_runs == r0, 'a fused pass took q4 over \$store:source'
	g_store_colscan_off = false
	r1 := g_fused_runs
	b := sqc_run(h, q4)
	assert g_fused_runs > r1, 'q4 over column sources did not run on the column engine'
	assert b == a
}

// cx-platform-store#118: a source one of whose elements lacks a column the statement reads is
// bound to the column list all the same, the lacking name read as [$map-get $v "name"]:
// `$v@total` over an order with no total is absence, and so is the tolerant read over a record
// with no cell (where `$v.total` refuses). The rows are the source path's on the three arms —
// the statements of the differential above over this sample, and these, each reading a column
// some row lacks under a WHERE kind, an aggregate, a group key, a sort key.
const sqc_lacking = [
	'SELECT o.id FROM orders o WHERE o.total IS NULL ORDER BY o.id',
	'SELECT count(*) AS n FROM orders o WHERE o.total IS NOT NULL',
	'SELECT o.id, o.total FROM orders o WHERE o.total < 100 ORDER BY o.id',
	'SELECT o.id FROM orders o WHERE NOT o.total > 100 ORDER BY o.id',
	'SELECT o.id FROM orders o WHERE o.total BETWEEN 10 AND 300 ORDER BY o.id',
	'SELECT o.id FROM orders o WHERE o.total IN (37, 74, 111) OR o.qty = 5 ORDER BY o.id LIMIT 40',
	'SELECT o.id FROM orders o WHERE o.total > o.customer_id * 40 ORDER BY o.id LIMIT 40',
	"SELECT c.id, c.city FROM customers c WHERE c.city <> 'Boston' ORDER BY c.id",
	'SELECT c.city, count(*) AS n FROM customers c GROUP BY c.city ORDER BY c.city',
	'SELECT o.id, o.total FROM orders o ORDER BY o.total DESC, o.id LIMIT 7 OFFSET 2',
	'SELECT o.id, o.total FROM orders o ORDER BY o.total, o.id LIMIT 60',
	'SELECT o.region, sum(o.total) AS t, avg(o.total) AS a, count(o.total) AS k FROM orders o GROUP BY o.region ORDER BY o.region',
	'SELECT o.id, c.city FROM orders o JOIN customers c ON c.id = o.customer_id WHERE c.city IS NULL ORDER BY o.id LIMIT 20',
]

fn test_a_source_whose_elements_lack_a_column_reads_them_absence_tolerant() {
	h := sqc_sample('mem://sqc-sparse')
	for sq in sqc_lacking {
		a, b, c := sqc_arms(h, sq)
		assert a.len > 4, '${sq}: no rows: ${a}'
		assert b == a, 'the tolerant read + fused differs from the source path\n${sq}\nsource: ${a}\nfused:  ${b}'
		assert c == a, 'the tolerant read + walker differs from the source path\n${sq}\nsource: ${a}\nwalker: ${c}'
	}
	// the comprehension that runs reads the lacking name tolerant and every other as a member
	src := store_sql_translate(sqc_statements[3]) or { panic(err.msg()) }
	prog := cx.parse_program(src) or { panic(err.msg()) }
	mut bindings := map[string]cx.Node{}
	bindings['srv'] = h
	run := store_colscan_rewrite(prog.body as cx.ProgramForComp, mut bindings)
	rt := cx.program_node_to_source(cx.ProgramNode(run))
	// (the canonical text writes the name single-quoted)
	assert rt.contains("[\$map-get \$t-o 'total']") && rt.contains("[\$map-get \$t-c 'city']"), rt
	assert rt.contains('\$t-o.customer_id') && !rt.contains('\$store:source'), rt
	// explain reads no document: it names the decision the text allows and its condition
	e := sqc_explain(h, sqc_statements[3])
	assert e.contains("tolerant='customer_id total'")
		&& e.contains("when='every element carries the columns'"), e
}

// an attribute written null is a cell, absence is none: the tolerant read keeps them apart as
// `$v@x` does (`<> 5` keeps the null row and not the absent one; `< 9` refuses on the null)
fn test_null_and_absent_stay_apart_on_the_tolerant_read() {
	caps_set_all()
	h := store_open_impl('mem://sqc-nullabs', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	sqc_put(h, '[t id=1 x=null]')
	sqc_put(h, '[t id=2]')
	sqc_put(h, '[t id=3 x=5]')
	sqc_put(h, '[t id=4 x=7]')
	for sq in ['SELECT t.id FROM t t WHERE t.x <> 5 ORDER BY t.id',
		'SELECT t.id FROM t t WHERE t.x IS NULL ORDER BY t.id',
		'SELECT t.id, t.x FROM t t ORDER BY t.id', 'SELECT count(t.x) AS n FROM t t'] {
		a, b, c := sqc_arms(h, sq)
		assert b == a && c == a, '${sq}\nsource: ${a}\nfused:  ${b}\nwalker: ${c}'
		if sq.contains('<> 5') {
			// the null row is kept, the absent one is not
			assert a.contains('id=1') && !a.contains('id=2') && a.contains('id=4'), '${sq}: ${a}'
		}
	}
	// `< 9` refuses on the null cell — on every arm alike (the refusal's code; its position
	// is in the text that ran)
	sq := 'SELECT t.id FROM t t WHERE t.x < 9 ORDER BY t.id'
	mut codes := []string{}
	for arm in 0 .. 3 {
		g_store_colscan_off = arm == 0
		g_fused_force_off = arm == 2
		mut env := code.new_sandbox_env()
		r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
			panic('sql: ${err}')
		}
		g_store_colscan_off = false
		g_fused_force_off = false
		assert is_err_value(r), '${sq}, arm ${arm}: answered ${render_canonical(r)}'
		codes << render_canonical(r).all_after('code=').all_before(' ')
	}
	assert codes[1] == codes[0] && codes[2] == codes[0], '${sq}: refusals ${codes}'
}

fn sqc_explain(h cx.Node, sq string) string {
	r := store_explain_query([h, cx.mk_string(sq)])
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

// explain-query names each source's decision: the columns a scan reads, or
// why a source stays whole
fn test_explain_names_each_scan_decision() {
	h := sqc_sample('mem://sqc-explain')
	e4 := sqc_explain(h, sqc_statements[3])
	assert e4.contains('[column-scan var=t-o source='), e4
	assert e4.contains('[column-scan var=t-c source='), e4
	// the columns are exactly the names the statement reads, in first-use order
	assert e4.contains("columns='customer_id total'"), e4
	assert e4.contains("columns='id city'"), e4
	// a source read for its rows alone is a column scan of no column
	ec := sqc_explain(h, 'SELECT count(*) AS n FROM orders')
	assert ec.contains('[column-scan var=t-orders source=') && ec.contains("columns=''"), ec
	es := sqc_explain(h, sqc_statements[9])
	assert es.contains('[declined var=t-c source='), es
	assert es.contains('the row is used whole'), es
	assert !es.contains('[column-scan '), es
	// the scan is off: every source is declined, by name
	g_store_colscan_off = true
	eo := sqc_explain(h, sqc_statements[3])
	g_store_colscan_off = false
	assert eo.contains('[declined var=t-o source=') && eo.contains('CX_STORE_COLSCAN=0'), eo
}

// a name read inside an interpolated string, or the row passed whole, keeps
// the source — the rewrite never changes what a string or a call sees
fn test_a_variable_used_whole_keeps_its_source() {
	src := '[?for [in \$t-o [\$store:source \$srv "//orders"]] [where [= \$t-o@paid true]] [yield [\$count \$t-o]]]'
	prog := cx.parse_program(src) or { panic(err.msg()) }
	comp := (prog.body as cx.ProgramForComp)
	plan := store_colscan_plan(comp)
	assert plan.len == 1
	assert !plan[0].ok, 'a whole use was rewritten'
	src2 := '[?for [in \$t-o [\$store:source \$srv "//orders"]] [yield [?str "{\$t-o@id}"]]]'
	prog2 := cx.parse_program(src2) or { panic(err.msg()) }
	plan2 := store_colscan_plan(prog2.body as cx.ProgramForComp)
	assert plan2.len == 1 && !plan2[0].ok, 'a name read inside a string was rewritten'
	src3 := '[?for [in \$t-o [\$store:source \$srv "//orders"]] [yield [row id=\$t-o@id q=\$t-o@qty]]]'
	prog3 := cx.parse_program(src3) or { panic(err.msg()) }
	plan3 := store_colscan_plan(prog3.body as cx.ProgramForComp)
	assert plan3.len == 1 && plan3[0].ok, plan3[0].why
	assert plan3[0].names == ['id', 'qty']
}

// ── SELECT * expands to the table's catalog columns (cx-platform-store#102) ───
// `*` (and `t.*`) is the table's columns in the catalog summary's order (the order
// information_schema.columns reports) before translation, so the statement takes the
// column path a named-column statement takes. On a table whose rows do not all carry
// every column the answer is the catalog's columns with NULL where a row lacks one
// (RULING on #102's BAR-ASK: (a)).

fn sqs_session(h cx.Node) PgSession {
	return PgSession{
		mount: 'main'
		user:  'alice'
		local: h
	}
}

// a wire statement's answer: its columns, then each row's cells (NULL: absent)
fn sqs_wire(h cx.Node, q string) []string {
	mut s := sqs_session(h)
	rows, cols, _, perr := pg_run(mut s, q, []?string{}, []int{})
	if e := perr {
		assert false, '${q}: ${e.bytestr()}'
	}
	mut out := [cols.join(',')]
	for r in rows {
		mut cells := []string{}
		for c in cols {
			v, present := pg_cell(r, c)
			cells << if present { v } else { 'NULL' }
		}
		out << cells.join(',')
	}
	return out
}

fn sqs_loads(h cx.Node) u64 {
	ms := store_for_guard(h) or { panic('no store') }
	return ms.doc_loads
}

fn sqs_open_cc(url string, dense bool) cx.Node {
	h := sqc_sample_of(url, dense)
	if e := store_col_cache_apply(h, '100000000') {
		panic('col-cache: ${render_canonical(e)}')
	}
	return h
}

// (i) on a mount whose columns are built (col-cache, after one visit), SELECT * … LIMIT n
// loads no document, and its plan is a column scan
fn test_select_star_on_built_columns_loads_no_document() {
	h := sqs_open_cc('mem://sqs-built', true)
	sqs_wire(h, 'SELECT count(*) AS n FROM orders')
	l0 := sqs_loads(h)
	got := sqs_wire(h, 'SELECT * FROM orders LIMIT 200')
	assert got.len == 201, '${got.len} lines'
	assert got[0] == 'id,customer_id,sku,qty,total,paid,region', got[0]
	tab := sqs_wire(h, 'SELECT t.* FROM public.orders t LIMIT 5')
	assert tab == got[..6], '${tab}'
	assert sqs_loads(h) == l0, 'SELECT * loaded ${sqs_loads(h) - l0} documents'
	src, names := pg_translate(h, 'SELECT * FROM orders LIMIT 200', []?string{}, []int{}) or {
		panic(err.msg())
	}
	assert names == ['id', 'customer_id', 'sku', 'qty', 'total', 'paid', 'region']
	e := render_canonical(store_explain_query([h, cx.mk_element(cx.Element{
		name:  'cx:expr'
		items: [cx.mk_string(src)]
	})]))
	assert e.contains('[column-scan var=t-orders source='), e
}

// (ii) its rows equal the named-column statement's and the walker's — column order included —
// for LIMIT, a WHERE on a key, ORDER BY
fn test_select_star_equals_the_named_columns_and_the_walker() {
	h := sqs_open_cc('mem://sqs-eq', true)
	named := 'id, customer_id, sku, qty, total, paid, region'
	for tail in ['LIMIT 37', 'WHERE id = 500', 'WHERE region = \'east\' ORDER BY total DESC, id LIMIT 9',
		'ORDER BY qty, id DESC'] {
		star := sqs_wire(h, 'SELECT * FROM orders ${tail}')
		assert star == sqs_wire(h, 'SELECT ${named} FROM orders ${tail}'), tail
		g_store_colscan_off = true
		walker := sqs_wire(h, 'SELECT * FROM orders ${tail}')
		g_store_colscan_off = false
		assert star == walker, '${tail}\nstar:   ${star}\nwalker: ${walker}'
		assert star.len > 1, tail
	}
	p := sqs_wire(h, 'SELECT * FROM products WHERE sku = \'SKU-1017\'')
	assert p == ['sku,name,price', 'SKU-1017,p17,1999.5'], '${p}'
}

// (iii) a table whose rows do not all carry every column: the catalog's columns, NULL where
// a row lacks one — the same set whatever rows the statement returns
fn test_select_star_on_a_sparse_table_answers_the_catalog_columns() {
	h := sqc_sample('mem://sqs-sparse')
	r9 := sqs_wire(h, 'SELECT * FROM customers WHERE id = 9')
	assert r9 == ['id,name,city,vip', '9,c9,NULL,false'], '${r9}'
	r8 := sqs_wire(h, 'SELECT * FROM customers WHERE id = 8')
	assert r8[0] == r9[0], '${r8}'
	o := sqs_wire(h, 'SELECT * FROM orders WHERE id = 13')
	assert o[0] == 'id,customer_id,sku,qty,total,paid,region' && o[1].contains(',NULL,'), '${o}'
}
