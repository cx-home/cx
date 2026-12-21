module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import json
import os

// store_pgcat_test.v — cx-platform-store#92: the standard pg_catalog the
// Postgres listener answers (store.md §6.6). The catalog engine runs over a
// fixed per-query view; the statements are the ones real clients send
// (conformance/pgwire/*.jsonl — psql captured on the wire against
// PostgreSQL 16), and each answer must carry the columns PostgreSQL answered.

struct PgcatCapture {
	client string
	step   string
	stmt   string @[json: 'sql']
	cols   []string
	params []string
}

fn pgcat_test_view() PgcatView {
	return PgcatView{
		db:       'main'
		user:     'alice'
		pid:      7
		settings: {
			'server_version': '16.0 (cx store SQL facade)'
			'search_path':    'public'
		}
		tables:   [
			PgcatTable{
				name:    'orders'
				cols:    ['id', 'region', 'total', 'paid']
				types:   ['bigint', 'text', 'numeric', 'boolean']
				notnull: [true, true, false, true]
				rows:    4
			},
			PgcatTable{
				name:    'customers'
				cols:    ['id', 'name']
				types:   ['bigint', 'text']
				notnull: [true, true]
				rows:    2
			},
		]
	}
}

// pgcat_cells: a result's rows as text, NULL as 'NULL' (arrays of ?string
// do not compare with ==)
fn pgcat_cells(r PgcatResult) [][]string {
	return r.rows.map(it.map(it or { 'NULL' }))
}

fn pgcat_q(q string) PgcatResult {
	return pgcat_exec(pgcat_test_view(), q, []?string{}, false) or {
		assert false, 'refused: ${err.msg()}\n${q}'
		PgcatResult{}
	}
}

fn pgcat_captures(name string) []PgcatCapture {
	text := os.read_file(os.join_path(os.dir(@FILE), '..', '..', 'conformance', 'pgwire', name)) or {
		panic('read ${name}: ${err}')
	}
	mut out := []PgcatCapture{}
	for line in text.split_into_lines() {
		if line.trim_space() == '' {
			continue
		}
		out << json.decode(PgcatCapture, line) or { panic('decode: ${err}') }
	}
	return out
}

fn test_pgcat_rewrite_dialect() {
	v := pgcat_test_view()
	// a cast's argument names the item, as PostgreSQL names it; OPERATOR(~)
	// is REGEXP; COLLATE is dropped
	assert pgcat_rewrite("SELECT c.oid::pg_catalog.regclass FROM pg_catalog.pg_class c WHERE c.relname OPERATOR(pg_catalog.~) '^(orders)$' COLLATE pg_catalog.default",
		v)! == 'SELECT pgcat_regclass ( c . oid ) AS "oid" FROM pg_catalog . pg_class c WHERE c . relname REGEXP \'^(orders)$\''
	assert pgcat_rewrite("SELECT pg_catalog.array_to_string(d.datacl, E'\\n') FROM x", v)! == "SELECT array_to_string ( d . datacl , '\n' ) AS \"array_to_string\" FROM x"
	assert pgcat_rewrite("SELECT 1 WHERE 'd' = any(stxkind) AND n.nspname <> ALL ('{a,b}'::text[])",
		v)! == 'SELECT 1 AS "?column?" WHERE pgcat_any_eq ( \'d\' , stxkind ) AND NOT pgcat_any_eq ( n . nspname , \'{a,b}\' )'
	assert pgcat_rewrite('SELECT current_user, current_schema()', v)! == 'SELECT \'alice\' AS "current_user" , current_schema ( ) AS "current_schema"'
	assert pgcat_rewrite('SELECT x FROM t WHERE a = $1', v)! == 'SELECT x AS "x" FROM t WHERE a = ?1'
}

fn test_pgcat_tables_columns_types() {
	r := pgcat_q("SELECT c.relname, a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull FROM pg_catalog.pg_class c JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace WHERE n.nspname = 'public' AND a.attnum > 0 ORDER BY c.relname, a.attnum")
	assert r.cols == ['relname', 'attname', 'format_type', 'attnotnull']
	assert r.oids == [19, 19, 25, 16]
	got := r.rows.map(it.map(it or { 'NULL' }).join(' '))
	assert got == ['customers id bigint t', 'customers name text t', 'orders id bigint t',
		'orders region text t', 'orders total numeric f', 'orders paid boolean t']
}

fn test_pgcat_database_schema_settings() {
	assert pgcat_cells(pgcat_q("SELECT datname FROM pg_catalog.pg_database WHERE datallowconn ORDER BY 1")) == [
		['main'],
	]
	ns := pgcat_q("SELECT nspname FROM pg_namespace WHERE nspname !~ '^pg_' AND nspname <> 'information_schema'")
	assert pgcat_cells(ns) == [['public']]
	assert pgcat_q('SELECT current_schemas(false), version()').rows[0][0] or { '' } == '{public}'
	assert pgcat_cells(pgcat_q("SELECT setting FROM pg_catalog.pg_settings WHERE name = 'search_path'")) == [
		['public'],
	]
}

fn test_pgcat_empty_relations_answer_zero_rows() {
	for rel in ['pg_index', 'pg_constraint', 'pg_description', 'pg_proc', 'pg_attrdef',
		'pg_trigger', 'pg_inherits', 'pg_views', 'pg_extension'] {
		r := pgcat_q('SELECT * FROM pg_catalog.${rel}')
		assert r.rows.len == 0, rel
		assert r.cols.len > 0, rel
	}
}

fn test_pgcat_refusal_is_a_sqlstate() {
	pgcat_exec(pgcat_test_view(), 'SELECT * FROM pg_catalog.pg_nonesuch', []?string{},
		false) or {
		assert err.msg().starts_with('42P01|'), err.msg()
		return
	}
	assert false, 'an unknown relation answered'
}

// the psql \l \dn \dt \d statements, captured on the wire against
// PostgreSQL 16: every one answers, with PostgreSQL's columns
fn test_pgcat_psql_capture_replays() {
	caps := pgcat_captures('psql.jsonl')
	assert caps.len >= 13
	mut oid := ''
	for c in caps {
		q := c.stmt.replace('$' + '{OID}', oid)
		r := pgcat_q(q)
		assert r.cols == c.cols, '${c.step}: ${r.cols} != ${c.cols}\n${q}'
		if c.step == '\\l' {
			assert r.rows.len == 1 && (r.rows[0][0] or { '' }) == 'main'
		}
		if c.step == '\\dn' {
			assert r.rows.map(it[0] or { '' }) == ['public']
		}
		if c.step == '\\dt' {
			assert r.rows.map(it[1] or { '' }) == ['customers', 'orders']
			assert r.rows.map(it[2] or { '' }) == ['table', 'table']
		}
		if c.stmt.contains('Get matching relations to describe') {
			assert r.rows.len == 1, 'orders resolves to one relation'
			oid = r.rows[0][0] or { '' }
		}
		if c.stmt.contains('Get per-column information') {
			assert pgcat_cells(r).map('${it[0]} ${it[1]}') == ['id bigint',
				'region text', 'total numeric', 'paid boolean']
		}
	}
	assert oid != ''
}

// the statements the PostgreSQL JDBC driver's DatabaseMetaData and
// DBeaver's PostgreSQL navigator send (conformance/pgwire/drivers.jsonl, read
// from their sources; each one's columns are what PostgreSQL 16 answered)
fn test_pgcat_driver_statements_replay() {
	caps := pgcat_captures('drivers.jsonl')
	assert caps.len >= 26
	for c in caps {
		if !pgcat_is_catalog(c.stmt) {
			continue // a statement over the documents (the Data tab's SELECT *): the wire replay reads it
		}
		mut ps := []?string{}
		for p in c.params {
			ps << if p == '$' + '{DB}' {
				'main'
			} else if p == '$' + '{OID:orders}' {
				'16400'
			} else {
				p
			}
		}
		r := pgcat_exec(pgcat_test_view(), c.stmt, ps, false) or {
			assert false, '${c.step}: ${err.msg()}'
			continue
		}
		assert r.cols == c.cols, '${c.step}: ${r.cols} != ${c.cols}'
		if c.step.starts_with('getTables') {
			assert pgcat_cells(r).map('${it[2]}:${it[3]}') == ['customers:TABLE',
				'orders:TABLE']
		}
		if c.step.starts_with('getColumns') {
			assert pgcat_cells(r).map('${it[3]}:${it[4]}:${it[5]}') == [
				'id:20:t', 'region:25:t', 'total:1700:f', 'paid:16:t']
		}
		if c.step == 'getCatalogs' {
			assert pgcat_cells(r) == [['main']]
		}
		if c.step.contains('TableCache') {
			assert r.rows.len == 2
		}
		if c.step.contains('table columns') {
			assert r.rows.map(it[2] or { '' }) == ['id', 'region', 'total', 'paid']
		}
	}
}

// the binary formats the JDBC driver asks for once a statement is a named
// server statement (prepareThreshold): integers, floats, numeric
fn test_pgwire_binary_formats_round_trip() {
	for v in ['0', '10.5', '-3.25', '13437.60000', '0.0001', '123456789.123', '-0.5', '100000000'] {
		b := pg_numeric_encode(v) or { panic(err.msg()) }
		back := pg_numeric_decode(b) or { panic(err.msg()) }
		assert back == v, '${v} -> ${b.hex()} -> ${back}'
	}
	// 10.5 is ndigits 2, weight 0, sign +, dscale 1, digits 10 5000
	assert (pg_numeric_encode('10.5') or { []u8{} }).hex() == '000200000000000100' + '0a1388'
	assert (pg_bin_encode(20, '-2') or { []u8{} }).hex() == 'fffffffffffffffe'
	assert (pg_bin_encode(23, '16400') or { []u8{} }).hex() == '00004010'
	assert pg_bin_decode(20, [u8(0), 0, 0, 0, 0, 0, 0x40, 0x10]) or { '' } == '16400'
	assert (pg_bin_encode(16, 't') or { []u8{} }) == [u8(1)]
	pg_bin_encode(1184, '2026-01-01') or {
		assert err.msg().contains('no binary form')
		return
	}
	assert false, 'a type without a binary form answered'
}

// ── the kept catalog summary (cx-platform-store#101) ─────────────────────────
// A catalog statement reads the mount's catalog summary (store_sql_catalog_summary):
// kept on the store for its document set, rebuilt by one visit of the documents
// (never the all-documents list of store-iter-docs) after a put or delete; a
// FROM-less SELECT that names no catalog relation or function reads no document.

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

fn pgk_open(url string, colcache string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if colcache != '' {
		if e := store_col_cache_apply(h, colcache) {
			panic('col-cache: ${render_canonical(e)}')
		}
	}
	return h
}

fn pgk_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

// 8 customers (every 3rd has no city), 30 orders (every 7th has no total, one a float)
fn pgk_fill(h cx.Node) []string {
	mut hs := []string{}
	for i in 1 .. 9 {
		city := if i % 3 == 0 { '' } else { ' city="t${i % 4}"' }
		hs << pgk_put(h, '[customers id=${i} name="c${i}"${city}]')
	}
	for i in 1 .. 31 {
		total := if i % 7 == 0 { '' } else if i == 5 { ' total=12.5' } else { ' total=${i * 3}' }
		hs << pgk_put(h, '[orders id=${i} customer_id=${i % 8 + 1}${total} paid=${i % 2 == 0}]')
	}
	return hs
}

fn pgk_session(h cx.Node) PgSession {
	return PgSession{
		mount: 'main'
		user:  'alice'
		local: h
	}
}

fn pgk_loads(h cx.Node) u64 {
	ms := store_for_guard(h) or { panic('no store') }
	return ms.doc_loads
}

fn pgk_iters(h cx.Node) u64 {
	ms := store_for_guard(h) or { panic('no store') }
	return ms.iter_docs_calls
}

fn pgk_cat(mut s PgSession, q string) [][]string {
	res, perr := pg_catalog_run(mut s, q, []?string{}, false)
	assert perr == none, '${q}: refused'
	return pgcat_cells(res)
}

fn pgk_info(mut s PgSession, q string) string {
	rows, _, _, perr := pg_run(mut s, q, []?string{}, []int{})
	assert perr == none, '${q}: refused'
	return rows.map(render_canonical(it)).join('\n')
}

const pgk_tree = "SELECT c.relname, a.attname, a.attnum, a.attnotnull, pg_catalog.format_type(a.atttypid, a.atttypmod) FROM pg_catalog.pg_attribute a JOIN pg_catalog.pg_class c ON c.oid = a.attrelid WHERE c.relnamespace = 2200 AND a.attnum > 0 ORDER BY c.relname, a.attnum"
const pgk_info_cols = "SELECT table_name, column_name, ordinal_position, data_type, is_nullable FROM information_schema.columns ORDER BY table_name, ordinal_position"

// the view as it was built before the summary: every document of store-iter-docs walked
fn pgk_view_by_iter(h cx.Node) []string {
	docs := store_stdlib_builtin_inner('store-iter-docs', [h]) or { panic('iter') }
	mut order := []string{}
	mut cols := map[string][]string{}
	mut vals := map[string]map[string][]string{}
	mut counts := map[string]int{}
	mut present := map[string]map[string]int{}
	for entry in docs.element().items {
		if entry.is_element() {
			for n in entry.element().items {
				sql_catalog_walk(n, mut order, mut cols, mut vals, mut counts, mut present)
			}
		}
	}
	mut out := []string{}
	for t in order {
		for c in cols[t] {
			out << '${t} ${counts[t]} ${c} ${sql_catalog_type(vals[t][c])} ${present[t][c] >= counts[t]}'
		}
	}
	return out
}

fn pgk_view_lines(v PgcatView) []string {
	mut out := []string{}
	for t in v.tables {
		for i, c in t.cols {
			out << '${t.name} ${t.rows} ${c} ${t.types[i]} ${t.notnull[i]}'
		}
	}
	return out
}

// (i) the second catalog statement on an unchanged mount loads no document; the
// first loads each document once and never asks store-iter-docs for the list (iv)
fn test_a_second_catalog_statement_loads_no_document() {
	h := pgk_open('mem://pgk-second', '')
	pgk_fill(h)
	mut s := pgk_session(h)
	l0 := pgk_loads(h)
	i0 := pgk_iters(h)
	a := pgk_cat(mut s, pgk_tree)
	l1 := pgk_loads(h)
	assert l1 - l0 == 38, 'the first catalog statement loaded ${l1 - l0} documents (38 held)'
	assert a.len == 3 + 4, '${a}'
	b := pgk_cat(mut s, pgk_tree)
	assert b == a
	inf := pgk_info(mut s, pgk_info_cols)
	assert inf.contains('city') && inf.contains('total'), inf
	c := pgk_cat(mut s, "SELECT relname, reltuples FROM pg_catalog.pg_class WHERE relnamespace = 2200 ORDER BY 1")
	assert c.len == 2, '${c}'
	assert pgk_loads(h) == l1, 'an unchanged mount: ${pgk_loads(h) - l1} documents loaded again'
	assert pgk_iters(h) == i0, 'a catalog statement asked store-iter-docs for every document'
}

// (ii) a FROM-less SELECT naming no catalog relation or function reads nothing
fn test_from_less_constant_selects_load_no_document() {
	h := pgk_open('mem://pgk-const', '')
	pgk_fill(h)
	mut s := pgk_session(h)
	l0 := pgk_loads(h)
	assert pgk_cat(mut s, 'SELECT 1') == [['1']]
	r := pgk_cat(mut s, 'SELECT current_schema(), session_user')
	assert r == [['public', 'alice']], '${r}'
	v := pgk_cat(mut s, 'SELECT version()')
	assert v.len == 1 && v[0][0].contains('PostgreSQL'), '${v}'
	assert pgk_loads(h) == l0, 'a constant SELECT loaded ${pgk_loads(h) - l0} documents'
	assert pgk_iters(h) == 0
}

// (iii) a put of a row with a new attribute shows the column in the next answer of both
// catalogs; a delete of a table's last row drops the table
fn test_a_put_with_a_new_attribute_shows_in_the_next_catalog() {
	h := pgk_open('mem://pgk-put', '')
	hs := pgk_fill(h)
	mut s := pgk_session(h)
	a := pgk_cat(mut s, pgk_tree)
	assert !a.any(it[1] == 'coupon')
	assert !pgk_info(mut s, pgk_info_cols).contains('coupon')
	pgk_put(h, '[orders id=31 customer_id=2 total=9 paid=true coupon="X1"]')
	b := pgk_cat(mut s, pgk_tree)
	assert b.any(it[0] == 'orders' && it[1] == 'coupon' && it[3] == 'f'), '${b}'
	assert pgk_info(mut s, pgk_info_cols).contains('coupon'), 'information_schema.columns'
	// a second statement on the new set loads nothing again
	l := pgk_loads(h)
	pgk_cat(mut s, pgk_tree)
	assert pgk_loads(h) == l
	for k in hs[..8] {
		r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(k)]) or { panic('delete') }
		assert !is_err_value(r)
	}
	c := pgk_cat(mut s, "SELECT relname FROM pg_catalog.pg_class WHERE relnamespace = 2200 ORDER BY 1")
	assert c == [['orders']], '${c}'
}

// the summary answers exactly what the walk over store-iter-docs answered — table order,
// column order, types, nullability, row counts — over a cold tier, a cold delete and hot puts
fn test_the_summary_equals_the_walk_over_every_document() {
	base := os.join_path(os.temp_dir(), 'cx_pgk_cold_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	h := pgk_open('file://${base}/s', '')
	mut ms := store_for_guard(h) or { panic('no store') }
	ms.refs_floor = 2
	hs := pgk_fill(h)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hs[2])]) or { panic('delete') }
	assert !is_err_value(r)
	pgk_put(h, '[products sku="A" price=1.5]')
	pgk_put(h, '[customers id=99 name="z" vip=true]')
	want := pgk_view_by_iter(h)
	got := pgk_view_lines(pgcat_view(h) or { panic(err) })
	assert got == want, 'summary:\n${got.join('\n')}\nwalk:\n${want.join('\n')}'
}

// with col-cache, the catalog's rebuild and the column cache's visit are ONE visit, whichever
// statement comes first
fn test_the_catalog_and_the_column_cache_share_one_visit() {
	for first_catalog in [true, false] {
		h := pgk_open('mem://pgk-cc-${first_catalog}', '100000000')
		pgk_fill(h)
		mut s := pgk_session(h)
		ms := store_for_guard(h) or { panic('no store') }
		cc := unsafe { ms.col_cache }
		mut env := code.new_sandbox_env()
		if first_catalog {
			pgk_cat(mut s, pgk_tree)
		}
		r := store_planar_query_env('store-sql', [h, cx.mk_string('SELECT count(*) AS n FROM orders')], mut
			env) or { panic('sql') }
		assert !is_err_value(r)
		assert render_canonical(r).contains('n=30'), render_canonical(r)
		if !first_catalog {
			pgk_cat(mut s, pgk_tree)
		}
		pgk_info(mut s, pgk_info_cols)
		assert cc.visits == 1, 'catalog first ${first_catalog}: visits ${cc.visits}'
		assert ms.doc_loads == 38, 'catalog first ${first_catalog}: ${ms.doc_loads} documents loaded'
	}
}
