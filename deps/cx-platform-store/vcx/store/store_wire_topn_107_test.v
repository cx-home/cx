module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_wire_topn_107_test.v — cx-platform-store#107 piece P3 `wire-topn` (design
// issuecomment-7363212444 section 3 + issuecomment-7365974072 section 4): a single-table
// `ORDER BY … LIMIT n [OFFSET d]` through the Postgres wire (pg_run: the simple query, and the
// extended protocol's Execute with its bound parameters) and through `store-sql` answers from
// the column engine's bounded top-N (core cx-platform-store#107 P1, `g_fused_topn_runs`), not
// a sort of the whole column — and its rows are byte-equal to the full-sort path (the column
// scan off: $store:source and the walker's sort) and to the column scan with the fused engine
// forced off.
//
// The sample has ties on the sort keys (total repeats every 500 orders; qty has 5 values), so
// "ties broken as today" is read, not assumed. A table with a NULL (an absent attribute) in a
// column the statement reads was #107's stated limit (it kept $store:source, no top-N pass);
// since cx-platform-store#118 L1 the column scan reads such a column absent-tolerant
// ([$map-get $o "total"]) and since cx-core-code#334 the top-N pass takes that key, an absent
// cell sorting as a null does — its answer is still the full sort's, byte for byte
// (cx-platform-store#143).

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

const wt_orders = 3000

fn wt_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

// 3,000 orders (total repeats every 500 rows; with sparse, every 13th order has no total),
// 120 customers (names repeat every 97), put in an order that is not the id order
fn wt_sample(url string, sparse bool) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	for i in 1 .. 121 {
		wt_put(h, '[customers id=${i} name="c${(i * 31) % 97}" vip=${i % 7 == 0}]')
	}
	regions := ['east', 'west', 'north', 'south']
	for j in 0 .. wt_orders {
		i := ((j * 1237) % wt_orders) + 1 // every id once, not in id order
		total := if sparse && i % 13 == 0 { '' } else { ' total=${(i * 37) % 500}' }
		wt_put(h,
			'[orders id=${i} customer_id=${((i * 7) % 120) + 1} qty=${(i % 5) + 1}${total} paid=${i % 4 != 0} region="${regions[i % 4]}"]')
	}
	return h
}

fn wt_session(h cx.Node) PgSession {
	return PgSession{
		mount: 'main'
		user:  'alice'
		local: h
	}
}

// a wire statement's answer: its columns, then each row's cells (NULL: absent). With params,
// the extended protocol's Execute (pg_run with the Bind's values, as store_pgwire.v's 'E' arm).
fn wt_wire(h cx.Node, q string, params []?string) []string {
	mut s := wt_session(h)
	ptypes := []int{len: params.len}
	rows, cols, _, perr := pg_run(mut s, q, params, ptypes)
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

fn wt_sql(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		panic('sql: ${err}')
	}
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

fn wt_explain(h cx.Node, sq string) string {
	r := store_explain_query([h, cx.mk_string(sq)])
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

struct WtArms {
	full   []string // the column scan off: $store:source and the walker's whole sort
	topn   []string // the column scan with the fused engine (the bounded top-N)
	walker []string // the column scan with the fused engine forced off
	took   int      // g_fused_topn_runs moved by this many on the column arm
}

fn wt_wire_arms(h cx.Node, q string, params []?string) WtArms {
	g_store_colscan_off = true
	full := wt_wire(h, q, params)
	g_store_colscan_off = false
	r0 := g_fused_topn_runs
	topn := wt_wire(h, q, params)
	took := g_fused_topn_runs - r0
	g_fused_force_off = true
	walker := wt_wire(h, q, params)
	g_fused_force_off = false
	return WtArms{full, topn, walker, took}
}

// the four statement shapes of the design's P3 test, on the wire's simple query
const wt_statements = [
	'SELECT * FROM orders ORDER BY id LIMIT 200',
	'SELECT id, total FROM orders ORDER BY total DESC, id LIMIT 200',
	'SELECT * FROM orders ORDER BY id LIMIT 200 OFFSET 400',
	'SELECT id, total, qty FROM orders ORDER BY total DESC, id LIMIT 200 OFFSET 400',
	'SELECT id, qty, total FROM orders ORDER BY qty, total DESC, id DESC LIMIT 50 OFFSET 10',
	"SELECT id, total FROM orders WHERE region = 'east' ORDER BY total DESC, id LIMIT 200",
]

fn test_wire_order_by_limit_runs_the_bounded_top_n_and_answers_the_full_sort() {
	h := wt_sample('mem://wt-wire', false)
	for q in wt_statements {
		a := wt_wire_arms(h, q, []?string{})
		assert a.full.len > 50, '${q}: ${a.full.len} lines'
		assert a.topn == a.full, 'top-N differs from the full sort\n${q}\nfull: ${a.full}\ntopn: ${a.topn}'
		assert a.walker == a.full, 'walker differs from the full sort\n${q}'
		assert a.took == 1, '${q}: the bounded top-N did not take it (g_fused_topn_runs +${a.took})'
	}
	// the rows themselves: id order 1..200; then 401..600; ties on total by id
	first := wt_wire(h, wt_statements[0], []?string{})
	assert first.len == 201 && first[1].starts_with('1,') && first[200].starts_with('200,'), '${first[..3]}'
	off := wt_wire(h, wt_statements[2], []?string{})
	assert off.len == 201 && off[1].starts_with('401,') && off[200].starts_with('600,'), '${off[..3]}'
	desc := wt_wire(h, wt_statements[1], []?string{})
	assert desc[0] == 'id,total' && desc[1].ends_with(',499'), '${desc[..4]}'
}

// the extended protocol: Parse / Bind (a parameter) / Execute runs pg_run with the bound value
fn test_wire_extended_execute_runs_the_bounded_top_n() {
	h := wt_sample('mem://wt-ext', false)
	q := 'SELECT id, total FROM orders WHERE region = \$1 ORDER BY total DESC, id LIMIT 200'
	a := wt_wire_arms(h, q, [?string('west')])
	assert a.full.len == 201, '${a.full.len} lines'
	assert a.topn == a.full, 'top-N differs from the full sort (extended)\nfull: ${a.full}\ntopn: ${a.topn}'
	assert a.walker == a.full
	assert a.took == 1, 'the bounded top-N did not take the extended Execute (+${a.took})'
	// the same statement with the literal answers the same rows
	lit := wt_wire(h, q.replace('\$1', "'west'"), []?string{})
	assert lit == a.full
}

// store-sql: the same translation, the same pass
fn test_store_sql_order_by_limit_runs_the_bounded_top_n() {
	h := wt_sample('mem://wt-sql', false)
	for q in [
		'SELECT o.id, o.total FROM orders o ORDER BY o.total DESC, o.id LIMIT 200',
		'SELECT o.id, o.qty FROM orders o ORDER BY o.id LIMIT 200 OFFSET 400',
	] {
		g_store_colscan_off = true
		full := wt_sql(h, q)
		g_store_colscan_off = false
		r0 := g_fused_topn_runs
		topn := wt_sql(h, q)
		took := g_fused_topn_runs - r0
		assert topn == full, '${q}\nfull: ${full}\ntopn: ${topn}'
		assert took == 1, '${q}: the bounded top-N did not take it (+${took})'
	}
}

// explain-query on the issue's numeric statements: every source a column scan (the store
// rewrites `$t-x@col` to `$t-x.col` only then, and only then can the top-N pass take it)
fn test_explain_names_a_column_scan_for_each_order_by_limit_statement() {
	h := wt_sample('mem://wt-explain', false)
	for q in wt_statements[..4] {
		src, _ := pg_translate(h, q, []?string{}, []int{}) or { panic(err.msg()) }
		e := render_canonical(store_explain_query([h,
			cx.mk_element(cx.Element{
				name:  'cx:expr'
				items: [cx.mk_string(src)]
			})]))
		assert e.contains('[column-scan var=t-orders source='), '${q}: ${e}'
		assert !e.contains('[declined '), '${q}: ${e}'
	}
}

// a NULL (absent total) in the key column (cx-platform-store#143): #107 stated a top-N pass
// never took such a source ($store:source kept it). Since #118 L1 the store reads the column
// absent-tolerant and since cx-core-code#334 the bounded top-N takes that key, an absent total
// sorting as a null does (last in both directions) — so the pass takes it, and its answer is the
// full sort's and the walker's byte for byte, the windows that hold the NULLs included; explain
// names the column scan with the key read tolerant
fn test_a_null_in_the_key_column_runs_the_bounded_top_n_and_answers_the_full_sort() {
	h := wt_sample('mem://wt-null', true)
	mut nulls := 0
	for q in ['SELECT id, total FROM orders ORDER BY total, id LIMIT 200',
		'SELECT id, total FROM orders ORDER BY total DESC, id LIMIT 200 OFFSET 100',
		'SELECT id, total FROM orders ORDER BY total, id LIMIT 300 OFFSET 2700',
		'SELECT id, total FROM orders ORDER BY total DESC, id LIMIT 300 OFFSET 2700',
		'SELECT id, total FROM orders ORDER BY total, id LIMIT 3000'] {
		a := wt_wire_arms(h, q, []?string{})
		assert a.full.len > 200, '${q}: ${a.full.len} lines'
		assert a.topn == a.full, 'differs from the full sort with NULLs\n${q}\nfull: ${a.full}\ngot:  ${a.topn}'
		assert a.walker == a.full, 'walker differs from the full sort with NULLs\n${q}'
		assert a.took == 1, '${q}: the bounded top-N did not take the absent-tolerant key (+${a.took})'
		nulls += a.topn.filter(it.ends_with(',NULL')).len
		src, _ := pg_translate(h, q, []?string{}, []int{}) or { panic(err.msg()) }
		e := render_canonical(store_explain_query([h,
			cx.mk_element(cx.Element{
				name:  'cx:expr'
				items: [cx.mk_string(src)]
			})]))
		assert e.contains('[column-scan var=t-orders source='), '${q}: ${e}'
		assert e.contains('total'), '${q}: ${e}'
		assert e.contains("tolerant='"), '${q}: ${e}'
	}
	// the NULLs are in the answers the pass gave (the 230 orders with no total: every 13th id),
	// in both windows' ends and the whole list, where the full sort puts them
	assert nulls >= 2 * 230, 'NULL totals in the top-N answers: ${nulls}'
}

// a text key (core cx-platform-store#107 P2 topn-text-null): the DBeaver header click on a name
// column — bytewise string order, ties by the row's place, DESC, and a text key after a number
fn test_wire_order_by_a_text_key_runs_the_bounded_top_n() {
	h := wt_sample('mem://wt-text', false)
	for q in ['SELECT * FROM customers ORDER BY name LIMIT 50',
		'SELECT * FROM customers ORDER BY name DESC, id LIMIT 50 OFFSET 20',
		'SELECT id, region, total FROM orders ORDER BY region, total DESC LIMIT 200',
		'SELECT id, region FROM orders ORDER BY qty, region DESC, id LIMIT 200 OFFSET 400'] {
		a := wt_wire_arms(h, q, []?string{})
		assert a.full.len > 50, '${q}: ${a.full.len} lines'
		assert a.topn == a.full, 'top-N differs from the full sort (text key)\n${q}\nfull: ${a.full}\ntopn: ${a.topn}'
		assert a.walker == a.full, 'walker differs from the full sort (text key)\n${q}'
		assert a.took == 1, '${q}: the bounded top-N did not take a text key (+${a.took})'
	}
	first := wt_wire(h, 'SELECT id, name FROM customers ORDER BY name, id LIMIT 3', []?string{})
	// bytewise: 'c10' sorts before 'c2'
	assert first == ['id,name', '97,c0', '72,c1', '41,c10'], '${first}'
}
