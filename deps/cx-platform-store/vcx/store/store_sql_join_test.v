module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import time

// store_sql_join_test.v — store.md §6.6 (cx-platform-store#93): an
// equi-join is planned as a keyed lookup. `JOIN t ON t.k = <earlier side>`
// translates to the comprehension's [join SRC on COND as=NAME] clause
// (code.md §7.2: the source hashed by its key once, each row probing it), the
// rest of the ON condition a [where]; a join whose ON holds no such equality
// keeps the nested form — one generator a table and the condition a [where].
// The four statements of the issue run on the 420-row sample store
// (examples/cxstore/pgwire-sample/seed.cx) under a stated time bound: the
// three-table one ran for minutes as three nested generators.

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

// each statement of the issue answers inside this bound (the nested plan of
// the three-table statement took 31 s on box-2 arm64 and over a minute on x86)
const sqj_bound_ms = 5000

fn sqj_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

struct SqjOrder {
	id    int
	cust  int
	sku   string
	qty   int
	total int
	paid  bool
}

// the sample store of seed.cx: customers 60, products 40, orders 320 (the
// totals in cents) — and the orders, for the oracle below
fn sqj_sample(url string) (cx.Node, []SqjOrder, []string, []string) {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	first := ['Ada', 'Ben', 'Cleo', 'Dev', 'Eli', 'Fay', 'Gus', 'Hana', 'Ivo', 'Jun']
	last := ['Ng', 'Ortiz', 'Park', 'Quinn', 'Rossi', 'Shah']
	cities := ['Boston', 'Denver', 'Austin', 'Seattle', 'Chicago', 'Miami']
	items := ['hammer', 'rake', 'kettle', 'stapler', 'kite', 'drill', 'hose', 'pan']
	regions := ['east', 'west', 'north', 'south']
	mut names := ['']
	mut city := ['']
	for i in 1 .. 61 {
		names << '${first[i % 10]} ${last[i % 6]}'
		city << cities[(i * 7) % 6]
		sqj_put(h, '[customers id=${i} name="${names[i]}" city="${city[i]}" vip=${i % 7 == 0}]')
	}
	for k in 1 .. 41 {
		cents := ((k * 13) % 90) * 100 + 999
		sqj_put(h, '[products sku="SKU-${1000 + k}" name="${items[k % 8]} ${k}" price=${cents}]')
	}
	mut orders := []SqjOrder{}
	for i in 1 .. 321 {
		k := ((i * 11) % 40) + 1
		qty := (i % 5) + 1
		cents := ((k * 13) % 90) * 100 + 999
		o := SqjOrder{i, ((i * 7) % 60) + 1, 'SKU-${1000 + k}', qty, qty * cents, i % 4 != 0}
		orders << o
		sqj_put(h,
			'[orders id=${o.id} customer_id=${o.cust} sku="${o.sku}" qty=${o.qty} total=${o.total} paid=${o.paid} region="${regions[i % 4]}"]')
	}
	return h, orders, names, city
}

// the ids of the rows in order (each row's first entry is id=N)
fn sqj_ids(r string) []int {
	mut ids := []int{}
	for part in r.split('[row id=')[1..] {
		ids << part.all_before(' ').int()
	}
	return ids
}

// the oracle: orders by total descending, ties in id order (the stable sort
// of the flow order), the first n
fn sqj_top(orders []SqjOrder, paid_only bool, n int) []int {
	mut os := orders.filter(!paid_only || it.paid)
	os.sort_with_compare(fn (a &SqjOrder, b &SqjOrder) int {
		if a.total != b.total {
			return if a.total > b.total { -1 } else { 1 }
		}
		return if a.id < b.id { -1 } else { 1 }
	})
	return os[..n].map(it.id)
}

// the statement's rows and its time in ms
fn sqj_run(h cx.Node, sq string) (string, i64) {
	mut env := code.new_sandbox_env()
	t0 := time.now()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		panic('sql: ${err}')
	}
	ms := time.since(t0).milliseconds()
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r), ms
}

fn test_an_equi_join_is_planned_as_a_keyed_join() {
	p := store_sql_translate('SELECT o.id, c.name, p.name FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.sku = o.sku WHERE o.paid = true') or {
		panic(err.msg())
	}
	assert p.contains('[join [\$store:source \$srv "//customers"] on [= \$t-c@id \$t-o@customer_id] as=t-c]'), p
	assert p.contains('[join [\$store:source \$srv "//products"] on [= \$t-p@sku \$t-o@sku] as=t-p]'), p
	assert !p.contains('[in \$t-c '), 'the joined table is no generator of its own: ${p}'
	// either side of the equality may name the joined table
	q := store_sql_translate('SELECT o.id FROM orders o JOIN customers c ON o.customer_id = c.id') or {
		panic(err.msg())
	}
	assert q.contains('[join [\$store:source \$srv "//customers"] on [= \$t-o@customer_id \$t-c@id] as=t-c]'), q
}

fn test_the_rest_of_an_on_condition_is_a_where() {
	p := store_sql_translate('SELECT o.id FROM orders o JOIN customers c ON c.vip = true AND c.id = o.customer_id') or {
		panic(err.msg())
	}
	assert p.contains('[join [\$store:source \$srv "//customers"] on [= \$t-c@id \$t-o@customer_id] as=t-c]'), p
	assert p.contains('[where [= \$t-c@vip true]]'), p
}

fn test_a_join_with_no_equality_keeps_the_nested_form() {
	p := store_sql_translate('SELECT o.id FROM orders o JOIN customers c ON c.id < o.customer_id') or {
		panic(err.msg())
	}
	assert !p.contains('[join '), p
	assert p.contains('[in \$t-c [\$store:source \$srv "//customers"]]'), p
	assert p.contains('[where [< \$t-c@id \$t-o@customer_id]]'), p
	// an equality whose sides both read the joined table is no key
	q := store_sql_translate('SELECT o.id FROM orders o JOIN customers c ON c.id = c.vip') or {
		panic(err.msg())
	}
	assert !q.contains('[join '), q
}

fn test_the_four_statements_of_the_issue_answer_inside_the_bound() {
	h, orders, names, city := sqj_sample('mem://sqj-sample')
	r1, t1 := sqj_run(h,
		'SELECT o.id, c.name, o.total FROM orders o JOIN customers c ON c.id = o.customer_id ORDER BY o.total DESC, o.id LIMIT 3')
	top3 := sqj_top(orders, false, 3)
	assert sqj_ids(r1) == top3, r1
	assert r1.contains("name='${names[orders[top3[0] - 1].cust]}'"), r1
	r2, t2 := sqj_run(h,
		'SELECT o.id, p.name, o.qty FROM orders o JOIN products p ON p.sku = o.sku ORDER BY o.id LIMIT 3')
	assert sqj_ids(r2) == [1, 2, 3], r2
	r3, t3 := sqj_run(h,
		'SELECT o.id, c.name AS customer, p.name AS product, o.qty, o.total FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.sku = o.sku WHERE o.paid = true ORDER BY o.total DESC LIMIT 10')
	top10 := sqj_top(orders, true, 10)
	assert sqj_ids(r3) == top10, r3
	assert r3.contains("[row id=${top10[0]} customer='${names[orders[top10[0] - 1].cust]}' product="), r3
	r4, t4 := sqj_run(h,
		'SELECT c.city, count(*) AS n, sum(o.total) AS revenue FROM orders o JOIN customers c ON c.id = o.customer_id GROUP BY c.city')
	mut want := map[string]int{}
	for o in orders {
		want[city[o.cust]] += o.total
	}
	assert r4.count('[row ') == want.len, r4
	for cty, rev in want {
		// a city renders bare (`city=Austin`) or quoted when it is not one word (`city='New York'`)
		has_city := r4.contains('city=${cty} ') || r4.contains("city='${cty}' ")
		assert has_city && r4.contains('revenue=${rev}]'), '${cty} ${rev}: ${r4}'
	}
	for t in [t1, t2, t3, t4] {
		assert t < sqj_bound_ms, 'a statement took ${t} ms (bound ${sqj_bound_ms}): ${t1} ${t2} ${t3} ${t4}'
	}
	println('store_sql_join_test: ${t1} ${t2} ${t3} ${t4} ms (bound ${sqj_bound_ms})')
}

// a joined table is read and hashed once per statement, not once per row
// (store_join_hoist): 3,000 orders over 300 customers and 30 products
fn test_a_joined_table_is_read_once_per_statement() {
	caps_set_all()
	h := store_open_impl('mem://sqj-scale', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	for i in 1 .. 301 {
		sqj_put(h, '[customers id=${i} name="c${i}"]')
	}
	for k in 1 .. 31 {
		sqj_put(h, '[products sku="SKU-${k}" name="p${k}"]')
	}
	for i in 1 .. 3001 {
		sqj_put(h, '[orders id=${i} customer_id=${((i * 7) % 300) + 1} sku="SKU-${((i * 11) % 30) +
			1}" total=${i % 997} paid=${i % 4 != 0}]')
	}
	r, t := sqj_run(h,
		'SELECT o.id, c.name AS customer, p.name AS product FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.sku = o.sku WHERE o.paid = true ORDER BY o.total DESC, o.id LIMIT 3')
	assert sqj_ids(r) == [1993, 2990, 995], r
	assert t < sqj_bound_ms, 'the three-table statement over 3,000 orders took ${t} ms (bound ${sqj_bound_ms})'
	println('store_sql_join_test scale: ${t} ms')
}

fn test_a_comma_join_keys_on_a_where_equality() {
	p := store_sql_translate('SELECT o.id, c.name FROM orders o, customers c WHERE c.id = o.customer_id AND o.paid = true') or {
		panic(err.msg())
	}
	assert p.contains('[join [\$store:source \$srv "//customers"] on [= \$t-c@id \$t-o@customer_id] as=t-c]'), p
	assert p.contains('[where [= \$t-o@paid true]]'), p
	assert !p.contains('[in \$t-c '), p
	// a WHERE with no key for the comma table keeps the nested form and one [where]
	q := store_sql_translate('SELECT o.id FROM orders o, customers c WHERE c.id < o.customer_id AND o.paid = true') or {
		panic(err.msg())
	}
	assert !q.contains('[join '), q
	assert q.contains('[in \$t-c [\$store:source \$srv "//customers"]] [where [and [< \$t-c@id \$t-o@customer_id] [= \$t-o@paid true]]]'), q
}

// the listener and the store wire run a statement through
// store_server_query_planar: the same read-once of a joined table
fn test_the_listener_path_reads_a_joined_table_once() {
	caps_set_all()
	h := store_open_impl('mem://sqj-wire', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	for i in 1 .. 301 {
		sqj_put(h, '[customers id=${i} name="c${i}"]')
	}
	for k in 1 .. 31 {
		sqj_put(h, '[products sku="SKU-${k}" name="p${k}"]')
	}
	for i in 1 .. 3001 {
		sqj_put(h, '[orders id=${i} customer_id=${((i * 7) % 300) + 1} sku="SKU-${((i * 11) % 30) +
			1}" total=${i % 997} paid=${i % 4 != 0}]')
	}
	src := store_sql_translate('SELECT o.id, c.name AS customer, p.name AS product FROM orders o JOIN customers c ON c.id = o.customer_id JOIN products p ON p.sku = o.sku WHERE o.paid = true ORDER BY o.total DESC, o.id LIMIT 3') or {
		panic(err.msg())
	}
	t0 := time.now()
	rows, rerr, ok := store_server_query_planar_rows(h, src)
	t := time.since(t0).milliseconds()
	assert ok, render_canonical(rerr)
	r := rows.map(render_canonical(it)).join(', ')
	assert sqj_ids('(${r})') == [1993, 2990, 995], r
	assert t < sqj_bound_ms, 'the listener path took ${t} ms over 3,000 orders (bound ${sqj_bound_ms})'
	println('store_sql_join_test wire: ${t} ms')
}
