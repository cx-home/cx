module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_colseek_test.v — cx-platform-store#112 (DESIGN-112, issuecomment-7379421146): a
// statement whose source the column scan leaves on $store:source (the row used whole: an
// UPDATE / DELETE's finder, SELECT *; or a column one row lacks) and whose [where] reads
// `$v@col = literal` reads only the documents the kept list finds — not every document.
//
// A store opened with col-cache whose lists are kept by the Postgres wire's own visit (pg_run's
// store_visit_ahead: the standing visit of #109 stands across the writes), and a twin with no
// cache holding the same documents. Each statement runs on both: the rows are the twin's, the
// kept store makes no visit, and the documents it decodes for the statement are the documents
// the statement returns or changes (a column scan decodes none).
//
// What a statement decodes is counted as MemStore.doc_loads (every store_doc_node) less what
// the standing visit's catch-up decoded (ColCache.decoded): the walk's reads and the seek's
// (ColCache.seek_decoded). A write's own reads (the delete's journal of the document it
// removes) are not the finder's: an UPDATE / DELETE is counted over its finder
// (SqlWrite.target_comp through store_server_query_planar_rows, as store_sql_write runs it),
// then written through pg_write and checked on the twin.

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

fn sk_open(url string, bytes string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if bytes != '' {
		if e := store_col_cache_apply(h, bytes) {
			panic('col-cache: ${render_canonical(e)}')
		}
	}
	return h
}

fn sk_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn sk_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('no store') }
}

// (visits, catch-up / visit decodes, seek decodes, every store_doc_node)
struct SkCount {
	visits  int
	decoded int
	seek    int
	loads   u64
}

fn sk_count(h cx.Node) SkCount {
	ms := sk_ms(h)
	cc := unsafe { ms.col_cache }
	return SkCount{
		visits:  cc.visits
		decoded: cc.decoded
		seek:    cc.seek_decoded
		loads:   ms.doc_loads
	}
}

// the documents a statement decoded between a and b: the walk's and the seek's, not the
// standing visit's catch-up
fn sk_stmt_decoded(a SkCount, b SkCount) int {
	return int(b.loads - a.loads) - (b.decoded - a.decoded)
}

fn sk_pg(h cx.Node, q string) []string {
	mut s := PgSession{
		local: h
	}
	rows, _, _, perr := pg_run(mut s, q, []?string{}, []int{})
	if m := perr {
		panic('${q}: ${m.bytestr()}')
	}
	return rows.map(render_canonical(it))
}

// a read through the planar path without the catalog summary (store_sql_translate: `SELECT *`
// yields the row whole)
fn sk_sql(h cx.Node, q string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(q)], mut env) or {
		panic('sql: ${err}')
	}
	assert !is_err_value(r), '${q}: ${render_canonical(r)}'
	return render_canonical(r)
}

// pg_write's answer: the command tag, or the refusal's text
fn sk_write(h cx.Node, q string) string {
	mut s := PgSession{
		local: h
	}
	tag, perr := pg_write(mut s, q, []?string{}, []int{})
	if m := perr {
		return 'refused: ${m.bytestr()}'
	}
	return tag
}

// the finder of an UPDATE / DELETE as store_sql_write runs it: its rows (sql-target elements)
fn sk_find(h cx.Node, q string) []string {
	w := store_sql_parse_write(q, []?string{}, []int{}) or { panic('${q}: ${err}') }
	src := w.target_comp() or { panic('${q}: ${err}') }
	mut ms := sk_ms(h)
	store_lock_enter(mut ms)
	rows, rerr, rok := store_server_query_planar_rows(h, src)
	store_lock_exit(mut ms)
	assert rok, '${q}: ${render_canonical(rerr)}'
	return rows.map(render_canonical(it))
}

fn sk_seed(plain cx.Node, kept cx.Node) {
	for h in [plain, kept] {
		for i in 1 .. 21 {
			sk_put(h, '[customers id=${i} name="c${i}" city="t${i % 4}"]')
		}
		for i in 1 .. 301 {
			sk_put(h, '[products id=${i} price=${i * 3 + 1} name="p${i}" sku="s${i}"]')
		}
		// two rows put as (id, price) only: `name` lacks on them; the same price twice
		sk_put(h, '[products id=9001 price=777]')
		sk_put(h, '[products id=9002 price=777]')
		for i in 1 .. 2101 {
			sk_put(h, '[orders id=${i} total=${(i * 37) % 900} cust=${i % 20 + 1}]')
		}
	}
}

// one statement read on both stores: rows equal, no visit, decoded = want (and the seek's count
// the same), the kept store's counters before and after
fn sk_read(plain cx.Node, kept cx.Node, label string, q string, want int, cat bool) {
	a := sk_count(kept)
	got := if cat { sk_pg(kept, q).join('\n') } else { sk_sql(kept, q) }
	b := sk_count(kept)
	exp := if cat { sk_pg(plain, q).join('\n') } else { sk_sql(plain, q) }
	n := sk_stmt_decoded(a, b)
	assert n == want, '${label}: decoded ${n} documents for ${want}'
	assert b.seek - a.seek == want, '${label}: seek_decoded +${b.seek - a.seek} for ${want}'
	assert b.visits == a.visits, '${label}: visits +${b.visits - a.visits}'
	assert got == exp, '${label}: rows differ from the uncached store\n  kept: ${got}\n  plain: ${exp}'
}

// one write: its finder counted (decoded = want), then written on both stores through
// pg_write — the same tag, no visit — and the table's count(*) after it, right, no visit
fn sk_wr(plain cx.Node, kept cx.Node, label string, q string, want int, table string) {
	a := sk_count(kept)
	found := sk_find(kept, q)
	b := sk_count(kept)
	n := sk_stmt_decoded(a, b)
	assert n == want, '${label}: decoded ${n} documents for ${want}'
	assert b.seek - a.seek == want, '${label}: seek_decoded +${b.seek - a.seek} for ${want}'
	assert found == sk_find(plain, q), '${label}: rows differ from the uncached store'
	c := sk_count(kept)
	tag := sk_write(kept, q)
	d := sk_count(kept)
	exp := sk_write(plain, q)
	assert tag == exp, '${label}: answered `${tag}`, the uncached store `${exp}`'
	assert d.visits == c.visits, '${label}: the write made ${d.visits - c.visits} visits'
	assert d.seek - c.seek == want, '${label}: the write sought ${d.seek - c.seek} documents for ${want}'
	cq := 'SELECT count(*) FROM ${table}'
	e := sk_count(kept)
	cnt := sk_pg(kept, cq)
	f := sk_count(kept)
	assert cnt == sk_pg(plain, cq), '${label}: then ${cq}: rows differ from the uncached store'
	assert f.visits == e.visits, '${label}: then ${cq}: visits +${f.visits - e.visits}'
}

fn test_a_where_on_a_kept_column_reads_only_the_documents_it_finds() {
	plain := sk_open('mem://sk-plain', '')
	kept := sk_open('mem://sk-kept', '100000000')
	sk_seed(plain, kept)
	// the wire's visit keeps the lists and the summary (the standing visit of #109)
	for t in ['products', 'orders', 'customers'] {
		assert sk_pg(kept, 'SELECT count(*) FROM ${t}') == sk_pg(plain, 'SELECT count(*) FROM ${t}')
	}
	v0 := sk_count(kept)
	assert v0.visits == 1, 'the first statements: visits ${v0.visits}'
	ms := sk_ms(kept)
	assert ms.col_stand != unsafe { nil }, 'the visit stands'

	sk_read(plain, kept, '(a) SELECT price FROM products WHERE id = 17', 'SELECT price FROM products WHERE id = 17',
		0, true)
	sk_read(plain, kept, '(b) SELECT name FROM products WHERE id = 23', 'SELECT name FROM products WHERE id = 23',
		1, true)
	sk_read(plain, kept, '(c) SELECT * FROM products WHERE id = 31 (the summary)', 'SELECT * FROM products WHERE id = 31',
		1, true)
	sk_read(plain, kept, '(c) SELECT * FROM products WHERE id = 31 (no summary)', 'SELECT * FROM products WHERE id = 31',
		1, false)
	sk_wr(plain, kept, '(d) UPDATE products SET price = 2 WHERE id = 41', 'UPDATE products SET price = 2 WHERE id = 41',
		1, 'products')
	sk_read(plain, kept, '(d) then SELECT price FROM products WHERE id = 41', 'SELECT price FROM products WHERE id = 41',
		0, true)
	sk_wr(plain, kept, '(e) DELETE FROM products WHERE id = 53', 'DELETE FROM products WHERE id = 53',
		1, 'products')
	sk_wr(plain, kept, '(f) DELETE FROM orders WHERE id = 1', 'DELETE FROM orders WHERE id = 1',
		1, 'orders')
	sk_wr(plain, kept, '(g) UPDATE products SET price = 2 WHERE id = 999999', 'UPDATE products SET price = 2 WHERE id = 999999',
		0, 'products')
	sk_wr(plain, kept, '(g) DELETE FROM orders WHERE id = 999999', 'DELETE FROM orders WHERE id = 999999',
		0, 'orders')
	sk_wr(plain, kept, '(g) UPDATE products SET price = 2 WHERE price = 777 (two rows)', 'UPDATE products SET price = 2 WHERE price = 777',
		2, 'products')
	assert sk_write(kept, 'DELETE FROM products WHERE price = 777').contains('matches 2 products records'), 'the write refuses two rows'
	assert sk_pg(kept, 'SELECT count(*) FROM products WHERE price = 777') == sk_pg(plain, 'SELECT count(*) FROM products WHERE price = 777'), 'nothing was written'
	sk_read(plain, kept, '(b) SELECT name FROM products WHERE id = 9001 (the row lacks name)', 'SELECT name FROM products WHERE id = 9001',
		1, true)
	v1 := sk_count(kept)
	assert v1.visits == v0.visits, 'the sequence made ${v1.visits - v0.visits} visits'
	// the key a row resolves to costs at most 32 bytes a row beside ids / ords (12)
	for i in 0 .. ms.col_stand.v.fills.len {
		mut t := ms.col_stand.v.fills[i]
		if !t.ok {
			continue
		}
		extra := t.held() - t.bytes - t.tail_bytes
		assert extra <= i64(t.ids.len) * 44, '//${t.name}: held() ${extra} bytes beside the columns for ${t.ids.len} rows'
	}
}

fn sk_explain(h cx.Node, q string) string {
	r := store_explain_query([h, cx.mk_string(q)])
	assert !is_err_value(r), '${q}: ${render_canonical(r)}'
	return render_canonical(r)
}

// slice S3: explain-query names the seek the statement's text and the store allow (it reads no
// document: whether the kept list stands is `when`); a store without col-cache, or the seek off,
// leaves the row-whole source declined
fn test_explain_names_the_seek() {
	kept := sk_open('mem://sk-ex', '100000000')
	plain := sk_open('mem://sk-ex-plain', '')
	for h in [kept, plain] {
		sk_put(h, '[products id=1 price=4 name="p1"]')
	}
	q := 'SELECT * FROM products WHERE id = 5'
	e := sk_explain(kept, q)
	assert e.contains('[seek var=t-products source=') && e.contains("by='id = 5'")
		&& e.contains("when='the kept list stands'"), 'explain, a kept store: ${e}'
	ep := sk_explain(plain, q)
	assert !ep.contains('[seek ') && ep.contains('the row is used whole'), 'explain, no col-cache: ${ep}'
	g_store_colseek_off = true
	eo := sk_explain(kept, q)
	g_store_colseek_off = false
	assert !eo.contains('[seek ') && eo.contains('the row is used whole'), 'explain, the seek off: ${eo}'
}

// slice S3: the wire's write makes the visit ahead its finder needs (store_visit_ahead with
// `//T` before the hold, as pg_run does for a read): a first UPDATE on a cold mount with
// col-cache makes the one visit, then seeks; the next UPDATE visits nothing and reads one
// document
fn test_a_first_update_on_a_cold_mount_visits_once_then_seeks() {
	plain := sk_open('mem://sk-cold-plain', '')
	kept := sk_open('mem://sk-cold', '100000000')
	sk_seed(plain, kept)
	a := sk_count(kept)
	assert a.visits == 0, 'a cold mount: visits ${a.visits}'
	q1 := 'UPDATE products SET price = 2 WHERE id = 7'
	assert sk_write(kept, q1) == sk_write(plain, q1)
	b := sk_count(kept)
	assert b.visits - a.visits == 1, 'a cold mount, UPDATE: visits +${b.visits - a.visits}'
	assert b.seek - a.seek == 1, 'a cold mount, UPDATE: seek_decoded +${b.seek - a.seek}'
	q2 := 'UPDATE products SET price = 3 WHERE id = 8'
	assert sk_write(kept, q2) == sk_write(plain, q2)
	c := sk_count(kept)
	assert c.visits == b.visits, 'the next UPDATE: visits +${c.visits - b.visits}'
	assert c.seek - b.seek == 1, 'the next UPDATE: seek_decoded +${c.seek - b.seek}'
	cq := 'SELECT id, price FROM products WHERE id = 7 OR id = 8 ORDER BY id'
	assert sk_pg(kept, cq) == sk_pg(plain, cq), 'the rows after the two UPDATEs differ from the uncached store'
}

fn sk_root(h cx.Node, key string) []u8 {
	mut ms := sk_ms(h)
	store_lock_enter(mut ms)
	r := (store_root(ms, key) or { panic('no root of ${key}') }).clone()
	store_lock_exit(mut ms)
	return r
}

// a root no live key holds: the document put, its root copied, the document deleted (its
// objects stay), as store_col_cache_test.v's co_spare_root makes it
fn sk_spare_root(h cx.Node, text string) []u8 {
	k := sk_put(h, text)
	r := sk_root(h, k)
	d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(k)]) or { panic('delete') }
	assert !is_err_value(d), 'delete: ${render_canonical(d)}'
	return r
}

// S1 case (i) (design-store112b 09:10 ET 12-03; cx-platform-store#111): after the lists are
// kept, a ref advance (store_ref_advance_local) moves a live products key to the root of another
// document whose id newly matches. The kept list is of another document set (DocSet.gen): the
// first statement after the replace makes the one visit and seeks the new document; the UPDATE's
// finder after it visits nothing and seeks one document; both answer as the twin.
fn test_a_seek_after_a_replaced_root_reads_the_new_document() {
	base := os.join_path(os.temp_dir(), 'cx_sk_over_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := sk_open('file://${base}/plain', '')
	kept := sk_open('file://${base}/kept', '100000000')
	mut kp := ''
	mut kk := ''
	for i in 1 .. 201 {
		d := '[products id=${i} price=${i * 3 + 1} name="p${i}" sku="s${i}"]'
		a := sk_put(plain, d)
		b := sk_put(kept, d)
		if i == 5 {
			kp, kk = a, b
		}
	}
	for h in [plain, kept] {
		sk_put(h, '[products id=9001 price=777]')
		for i in 1 .. 301 {
			sk_put(h, '[orders id=${i} total=${(i * 37) % 900} cust=${i % 20 + 1}]')
		}
	}
	for t in ['products', 'orders'] {
		assert sk_pg(kept, 'SELECT count(*) FROM ${t}') == sk_pg(plain, 'SELECT count(*) FROM ${t}')
	}
	v0 := sk_count(kept)
	assert v0.visits == 1, 'the first statements: visits ${v0.visits}'
	over := '[products id=4242 price=5 name="over" sku="o"]'
	pr := sk_spare_root(plain, over)
	cr := sk_spare_root(kept, over)
	mut pms := sk_ms(plain)
	mut kms := sk_ms(kept)
	store_ref_advance_local(mut pms, kp, pr)
	store_ref_advance_local(mut kms, kk, cr)
	q := 'SELECT name FROM products WHERE id = 4242'
	a := sk_count(kept)
	got := sk_pg(kept, q)
	b := sk_count(kept)
	assert got == sk_pg(plain, q), '(i) ${q} after the replace: rows differ from the uncached store\n  kept: ${got}'
	assert got.len == 1, '(i) ${q} after the replace: ${got.len} rows'
	assert b.visits - a.visits == 1, '(i) ${q} after the replace: visits +${b.visits - a.visits} (want +1)'
	n := sk_stmt_decoded(a, b)
	assert n == 1 && b.seek - a.seek == 1, '(i) ${q} after the replace: decoded ${n} documents for 1 (seek_decoded +${b.seek - a.seek})'
	sk_read(plain, kept, '(i) SELECT name FROM products WHERE id = 5 (the replaced document)', 'SELECT name FROM products WHERE id = 5',
		0, true)
	sk_wr(plain, kept, '(i) UPDATE products SET price = 7 WHERE id = 4242 (the replaced key)', 'UPDATE products SET price = 7 WHERE id = 4242',
		1, 'products')
}

// cx-platform-store#130: an UPDATE / DELETE whose WHERE holds no `col OP literal` conjunct — an
// IN list, an OR of comparisons, NOT, IS NULL, a column against a column — reads only the
// documents the kept list finds (its candidates: the rows the WHERE does not settle false on the
// kept columns), not every document. Three products lack `id` (the 1M set's 10,000 products
// lacking it): a comparison with absence keeps no row, so they are no candidates — but under a
// NOT the kept list does not settle them and they are read (the [where] decides). A write
// matching two rows is refused after reading those two documents.
fn test_a_where_of_in_or_not_is_null_or_two_columns_reads_only_the_documents_it_finds() {
	plain := sk_open('mem://sk130-plain', '')
	kept := sk_open('mem://sk130-kept', '100000000')
	sk_seed(plain, kept)
	for h in [plain, kept] {
		sk_put(h, '[products price=5 name="q1"]')
		sk_put(h, '[products price=6 name="q2"]')
		sk_put(h, '[products price=7 name="q3"]')
		sk_put(h, '[products id=8000 price=8000 name="eq" sku="e"]')
		sk_put(h, '[orders id=5000 total=7 cust=7]')
	}
	for t in ['products', 'orders', 'customers'] {
		assert sk_pg(kept, 'SELECT count(*) FROM ${t}') == sk_pg(plain, 'SELECT count(*) FROM ${t}')
	}
	v0 := sk_count(kept)
	assert v0.visits == 1, 'the first statements: visits ${v0.visits}'
	sk_wr(plain, kept, '(a) UPDATE … WHERE id IN (42, 999999)', 'UPDATE products SET price = 3 WHERE id IN (42, 999999)',
		1, 'products')
	sk_wr(plain, kept, '(b) UPDATE … WHERE id = 43 OR id = 999999', 'UPDATE products SET price = 4 WHERE id = 43 OR id = 999999',
		1, 'products')
	sk_wr(plain, kept, '(c) DELETE FROM products WHERE id IN (44, 999999)', 'DELETE FROM products WHERE id IN (44, 999999)',
		1, 'products')
	sk_wr(plain, kept, '(d) DELETE FROM orders WHERE id = 2 OR id = 999999', 'DELETE FROM orders WHERE id = 2 OR id = 999999',
		1, 'orders')
	sk_wr(plain, kept, '(e) UPDATE … WHERE id IN (45, 46) (two rows: refused)', 'UPDATE products SET price = 5 WHERE id IN (45, 46)',
		2, 'products')
	assert sk_write(kept, 'UPDATE products SET price = 5 WHERE id IN (45, 46)').contains('matches 2 products records'), 'the write refuses two rows'
	sk_wr(plain, kept, '(f) UPDATE … WHERE name IS NULL (9001, 9002: refused)', 'UPDATE products SET price = 6 WHERE name IS NULL',
		2, 'products')
	sk_wr(plain, kept, '(g) DELETE FROM orders WHERE NOT id < 2100 (2100, 5000: refused)', 'DELETE FROM orders WHERE NOT id < 2100',
		2, 'orders')
	sk_wr(plain, kept, '(h) UPDATE … WHERE price = id', 'UPDATE products SET price = 9 WHERE price = id',
		1, 'products')
	sk_wr(plain, kept, '(i) DELETE FROM orders WHERE total = cust', 'DELETE FROM orders WHERE total = cust',
		1, 'orders')
	// 300, 8000, 9001, 9002 and the three lacking id (unsettled under NOT)
	sk_wr(plain, kept, '(j) UPDATE … WHERE NOT id < 300', 'UPDATE products SET price = 9 WHERE NOT id < 300',
		7, 'products')
	sk_wr(plain, kept, '(k) DELETE FROM orders WHERE id IN (3) OR (total IS NULL AND id = 4)', 'DELETE FROM orders WHERE id IN (3) OR (total IS NULL AND id = 4)',
		1, 'orders')
	v1 := sk_count(kept)
	assert v1.visits == v0.visits, 'the sequence made ${v1.visits - v0.visits} visits'
	e := sk_explain(kept, 'SELECT * FROM products WHERE id IN (5, 6)')
	assert e.contains("by='id = 5 or id = 6'"), 'explain, IN: ${e}'
}
