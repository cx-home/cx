// cxdb_test.v — the in-module tests of cx-platform-db's V module (`module cxdb`).
//
// RS-24 (owner D28a, #1591): vcx/platform's one V package split by product,
// and a test that reaches a product's private internals moves with the
// product. The section below is carried from
// platform_misc_umbrella_test.v, which held it (the `// ── source:` stamp names
// the original file, as the umbrellas do). One spelling moved: the section
// built its strings with store_str, the store family's helper, which db does
// not pin, so it calls the cx.mk_string that helper wraps.

module cxdb

import code { render_canonical }
import cx
import os

// ── source: vcx/platform/sql_test.v ──

// Gated SQL surface test. Body is behind `$if cx_db_sqlite ?` so the default
// build (no flag) compiles this as a no-op and never links libsqlite3; with
// `-d cx_db_sqlite` it exercises exec/query (cap-free) via an in-memory DB.
fn test_sql_exec_and_query() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (id INTEGER, name TEXT, role TEXT)')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (?, ?, ?)'), cx.mk_string('1'),
			cx.mk_string('alice'), cx.mk_string('admin')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (?, ?, ?)'), cx.mk_string('2'),
			cx.mk_string('bob'), cx.mk_string('viewer')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (?, ?, ?)'), cx.mk_string('3'),
			cx.mk_string('carol'), cx.mk_string('admin')])

		// parameterized SELECT → CX rows, filtered + ordered by SQL
		res := sql_query_impl([h, cx.mk_string('SELECT name, role FROM t WHERE role = ? ORDER BY name'),
			cx.mk_string('admin')])
		assert res.is_element()
		if res.is_element() {
			assert res.element().name == 'rows'
			assert res.element().items.len == 2 // alice + carol
			first := res.element().items[0]
			assert first.is_element()
			if first.is_element() {
				assert first.element().name == 'row'
				// columns preserved in SELECT order: name, role
				assert first.element().items.len == 2
			}
		}

		// aggregate (unique-to-SQL power): GROUP BY + COUNT
		agg := sql_query_impl([h, cx.mk_string('SELECT role, COUNT(*) AS n FROM t GROUP BY role ORDER BY role')])
		assert agg.is_element()
		if agg.is_element() {
			assert agg.element().items.len == 2 // admin, viewer
		}
	}
}

// ── §6.1: the backend's state code is an ATTRIBUTE of the failure (1494-a) ──
//
// db_state_code.v's pure half is pinned here because the corpus can only REACH
// one of the four backends: pg and mysql have no engine in this build (sql-open
// answers CXER1100 before a statement runs) and redis has no server in a
// hermetic corpus, so each of those is graded through the map it publishes
// through. The sqlite seam is graded end to end below, and as a program by
// conformance/platform/db.cxd db-024 and db-030.

fn test_sqlite_result_code_maps_onto_the_classification_tables_class() {
	// The map is connector.md §3.8.3's table read row by row — the sqlite
	// column and the postgres column of the SAME failure.
	assert sqlite_sqlstate_class(1) == 42 // SQLITE_ERROR ↔ 42601, syntax
	assert sqlite_sqlstate_class(5) == 40 // SQLITE_BUSY ↔ 40P01, deadlock
	assert sqlite_sqlstate_class(6) == 40 // SQLITE_LOCKED ↔ 40P01, deadlock
	assert sqlite_sqlstate_class(19) == 23 // SQLITE_CONSTRAINT ↔ 23xxx
	// An EXTENDED result code classifies with its family: the primary code is
	// the low byte (SQLITE_CONSTRAINT_UNIQUE 2067, SQLITE_BUSY_SNAPSHOT 517).
	assert sqlite_sqlstate_class(2067) == 23
	assert sqlite_sqlstate_class(517) == 40
	// §6.1: ABSENT where the standard defines no class, never guessed.
	assert sqlite_sqlstate_class(4) == 0 // SQLITE_ABORT
	assert sqlite_sqlstate_class(0) == 0
}

fn test_redis_state_code_is_the_reply_prefix_word_never_its_sentence() {
	assert redis_error_prefix("ERR unknown command 'NOSUCHCMD'") == 'ERR'
	assert redis_error_prefix('WRONGTYPE Operation against a key holding the wrong kind of value') == 'WRONGTYPE'
	assert redis_error_prefix('NOAUTH') == 'NOAUTH'
	// NOT an error reply: a transport fault carried as a sentence has no prefix
	// word, and promoting an English word to a state code is the prose-reading
	// §6.1 exists to end.
	assert redis_error_prefix('read timeout on the redis socket') == ''
	assert redis_error_prefix('') == ''
}

fn db_state_attr_texts(backend string, state string) []string {
	mut out := []string{}
	for a in db_state_attrs(backend, state) {
		out << '${a.name}=${cx.scalar_value_str_public(a.value)}'
	}
	return out
}

fn test_each_backend_publishes_its_own_state_code_spelling() {
	assert db_state_attr_texts('sqlite', '19') == ['sqlite=19', 'sqlstate=23']
	assert db_state_attr_texts('sqlite', '4') == ['sqlite=4']
	// A SQLSTATE the engine itself reports is a five-CHARACTER string carried
	// verbatim: the leading zero and the letter both survive, which they would
	// not if the attribute were written through an integer.
	assert db_state_attr_texts('postgres', '08006') == ['sqlstate=08006']
	assert db_state_attr_texts('postgres', '40P01') == ['sqlstate=40P01']
	assert db_state_attr_texts('mysql', '42000') == ['sqlstate=42000']
	assert db_state_attr_texts('redis', 'ERR') == ['redis=ERR']
	// No backend state, no attribute.
	assert db_state_attr_texts('sqlite', '').len == 0
	assert db_state_attr_texts('postgres', '').len == 0
	assert db_state_attr_texts('redis', '').len == 0
}

fn test_a_sqlite_failure_carries_its_state_code_and_our_own_refusal_does_not() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		// §6's syntax error: sqlite answers SQLITE_ERROR (1), whose class in
		// §3.8.3's table is 42.
		syn := render_canonical(sql_query_impl([h, cx.mk_string('SELEKT 1')]))
		assert syn.contains('code=cx-err:CXER1120'), syn
		assert syn.contains('sqlite=1'), syn
		assert syn.contains('sqlstate=42'), syn
		// The message stays PROSE — the engine's own sentence, unchanged.
		assert syn.contains('near "SELEKT": syntax error'), syn
		// The constraint family (#1503): SQLITE_CONSTRAINT (19), class 23.
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (x INTEGER UNIQUE)')])
		con := render_canonical(sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (1), (1)')]))
		assert con.contains('sqlite=19'), con
		assert con.contains('sqlstate=23'), con
		sql_close_impl([h])
		// NO backend, NO attribute: the same CXER1120 raised BEFORE any engine
		// is reached — here a stale handle — carries neither.
		stale := render_canonical(sql_query_impl([h, cx.mk_string('SELECT 1')]))
		assert stale.contains('code=cx-err:CXER1120'), stale
		assert !stale.contains('sqlite='), stale
		assert !stale.contains('sqlstate='), stale
	}
}


// cx-private#1836 L6: [$sql-query] on sqlite answers exactly what it answered
// through run() — the rows the old path builds from run()'s SqlResult, here
// rebuilt from the same statement for comparison — NULL as '', no rows as
// [rows], a refusal as the sql_run_err of the same failure
fn l6_rows_via_run(h cx.Node, q string, params []SqlParam) cx.Node {
	res := sql_run_p([h, cx.mk_string(q)], params) or { return sql_run_err(err) }
	mut row_nodes := []cx.Node{}
	for r in res.rows {
		mut cols := []cx.Node{}
		for i, v in r {
			cn := if i < res.cols.len { res.cols[i] } else { 'col${i}' }
			cols << cx.mk_element(cx.Element{
				name:  cn
				items: [cx.mk_string(v)]
			})
		}
		row_nodes << cx.mk_element(cx.Element{
			name:  'row'
			items: cols
		})
	}
	return cx.mk_element(cx.Element{
		name:  'rows'
		items: row_nodes
	})
}

fn test_sqlite_query_nodes_answer_as_run() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (id INTEGER, name TEXT, note TEXT)')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (1, ?, NULL)'), cx.mk_string('alice')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (2, ?, ?)'), cx.mk_string('bob'),
			cx.mk_string('x')])
		for q in ['SELECT name, note FROM t ORDER BY id', 'SELECT id, name, note FROM t WHERE id = 9',
			'SELECT count(*) AS n FROM t', 'SELECT nope FROM t'] {
			got := sql_query_impl([h, cx.mk_string(q)])
			want := l6_rows_via_run(h, q, []SqlParam{})
			assert got.str() == want.str(), q
		}
		p := sql_params([cx.mk_string('bob')]) or { panic(err) }
		got := sql_query_impl([h, cx.mk_string('SELECT id FROM t WHERE name = ?'), cx.mk_string('bob')])
		want := l6_rows_via_run(h, 'SELECT id FROM t WHERE name = ?', p)
		assert got.str() == want.str()
	}
}

// cx-private#1836: [$sql-exec] on sqlite answers as through run() — two
// in-memory databases given one statement sequence, one through
// sql_exec_impl, one through run()'s SqlResult as sql_exec_impl built it
fn l6_exec_via_run(h cx.Node, q string, params []SqlParam) cx.Node {
	res := sql_run_p([h, cx.mk_string(q)], params) or { return sql_run_err(err) }
	return cx.mk_element(cx.Element{
		name:  'result'
		attrs: [
			cx.Attribute{
				name:  'changes'
				value: cx.sv_of(i64(res.changes))
			},
			cx.Attribute{
				name:  'last-rowid'
				value: cx.sv_of(res.last_rowid)
			},
		]
	})
}

fn test_sqlite_exec_node_answers_as_run() {
	$if cx_db_sqlite ? {
		a := sql_open_memory_for_test()
		b := sql_open_memory_for_test()
		qs := ['CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)', 'INSERT INTO t (name) VALUES (?)',
			'INSERT INTO t (name) VALUES (?)', 'UPDATE t SET name = ? WHERE id > 0',
			'SELECT name FROM t', 'INSERT INTO nope VALUES (?)', 'DELETE FROM t WHERE name = ?']
		for q in qs {
			np := q.count('?')
			mut args := [a, cx.mk_string(q)]
			mut ps := []SqlParam{}
			if np > 0 {
				args << cx.mk_string('x')
				ps = sql_params([cx.mk_string('x')]) or { panic(err) }
			}
			got := sql_exec_impl(args)
			want := l6_exec_via_run(b, q, ps)
			assert got.str() == want.str(), q
		}
	}
}

// cx-private#1836: the fast path binds from the arguments (bind_nodes) and only
// resets the statement — a later run that passes fewer parameters than the
// statement has reads NULL at the rest, as after run()'s release_stmt, and
// [param null=true] binds NULL at its position
fn test_sqlite_bind_nodes_leaves_no_binding_behind() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (id INTEGER PRIMARY KEY, a TEXT, b TEXT)')])
		ins := cx.mk_string('INSERT INTO t (a, b) VALUES (?, ?)')
		sql_exec_impl([h, ins, cx.mk_string('x1'), cx.mk_string('y1')])
		sql_exec_impl([h, ins, cx.mk_string('x2')])
		null_param := cx.mk_element(cx.Element{
			name:  'param'
			attrs: [cx.Attribute{
				name:  'null'
				value: cx.sv_of(true)
			}]
		})
		sql_exec_impl([h, ins, null_param, cx.mk_string('y3')])
		sql_exec_impl([h, ins, cx.mk_string('x4'), cx.mk_string('y4')])
		got := sql_query_impl([h, cx.mk_string("SELECT coalesce(a, '-') AS a, coalesce(b, '-') AS b FROM t ORDER BY id")])
		want := l6_rows_via_run(h, "SELECT coalesce(a, '-') AS a, coalesce(b, '-') AS b FROM t ORDER BY id",
			[]SqlParam{})
		assert cx.emit_node_bin(got) == cx.emit_node_bin(want)
		rows := got.element().items
		assert rows.len == 4
		want_ab := [['x1', 'y1'], ['x2', '-'], ['-', 'y3'], ['x4', 'y4']]
		for ri, r in rows {
			for ci in 0 .. 2 {
				v := r.element().items[ci].element().items[0].scalar_node().value.string_value()
				assert v == want_ab[ri][ci], '${ri} ${ci} ${v}'
			}
		}
		// a refusal of a bad parameter is the operand error, before any engine work
		bad := sql_exec_impl([h, ins, cx.mk_float(1.5), cx.mk_string('y')])
		assert bad.is_element() && bad.element().name == 'err'
		bb := cx.emit_node_bin(bad).bytestr()
		assert bb.contains('CXER0100') && bb.contains('bind parameter 1'), bb
	}
}

// db_access.md §7.1 (cx-platform-db#8): an int parameter binds as the SQL
// integer it is on both of sqlite's paths — bind_nodes (the round trip's) and
// run()'s SqlParam (sql_params: the decimal text for postgres and mysql, the
// integer for sqlite) — and a string beside it as text; a float refuses
fn test_an_int_parameter_binds_an_sql_integer_on_both_paths() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		defer {
			sql_close_impl([h])
		}
		q := 'SELECT typeof(?) AS a, ? + 1 AS b, typeof(?) AS c'
		args := [cx.mk_int(7), cx.mk_int(-8), cx.mk_string('7')]
		p := sql_params(args) or { panic(err) }
		assert p[0].int_ && p[0].ival == 7 && p[0].value == '7'
		assert p[1].int_ && p[1].ival == -8 && p[1].value == '-8'
		assert !p[2].int_ && p[2].value == '7'
		mut all := [h, cx.mk_string(q)]
		all << args
		got := sql_query_impl(all)
		want := l6_rows_via_run(h, q, p)
		assert got.str() == want.str()
		cells := got.element().items[0].element().items.map(it.element().items[0].scalar_node().value.string_value())
		assert cells == ['integer', '-7', 'text'], '${cells}'
		bad := sql_query_impl([h, cx.mk_string('SELECT ? AS a'), cx.mk_float(7.5)])
		bb := cx.emit_node_bin(bad).bytestr()
		assert bb.contains('CXER0100') && bb.contains('bind parameter 1 is not a string or int scalar'), bb
	}
}

// db_access.md §3 (cx-platform-db#8): a handle is plain data, so `[par]`
// workers may share one; one statement at a time runs on the connection, and
// every statement answers as it would alone. Eight threads on one in-memory
// handle each write their own value and read it back through one statement
// text they all share (one cached prepared statement): every read answers its
// own row, and the table holds every write. The connection is opened
// SQLITE_OPEN_NOMUTEX, so without the layer's per-connection lock two threads
// bind, step and reset one statement at once.
fn shared_handle_worker(h cx.Node, tid int, n int, want_tmpl string) int {
	mut bad := 0
	for i in 0 .. n {
		v := 'v${tid}x${i}'
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (?)'), cx.mk_string(v)])
		got := if i % 3 == 0 {
			p := sql_params([cx.mk_string(v)]) or { panic(err) }
			l6_rows_via_run(h, 'SELECT w FROM t WHERE w = ?', p)
		} else {
			sql_query_impl([h, cx.mk_string('SELECT w FROM t WHERE w = ?'), cx.mk_string(v)])
		}
		if render_canonical(got) != want_tmpl.replace('vTMPLx0', v) {
			bad++
		}
	}
	return bad
}

fn test_a_sqlite_handle_shared_by_threads_runs_one_statement_at_a_time() {
	$if cx_db_sqlite ? {
		r := sql_open_memory_for_test()
		sql_exec_impl([r, cx.mk_string('CREATE TABLE t (w TEXT)')])
		sql_exec_impl([r, cx.mk_string('INSERT INTO t VALUES (?)'), cx.mk_string('vTMPLx0')])
		want_tmpl := render_canonical(sql_query_impl([r, cx.mk_string('SELECT w FROM t WHERE w = ?'),
			cx.mk_string('vTMPLx0')]))
		assert want_tmpl.contains('vTMPLx0') && !want_tmpl.contains('err'), want_tmpl
		h := sql_open_memory_for_test()
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (w TEXT)')])
		mut ts := []thread int{}
		for tid in 0 .. 8 {
			ts << spawn shared_handle_worker(h, tid, 400, want_tmpl)
		}
		bad := ts.wait()
		assert bad == [0, 0, 0, 0, 0, 0, 0, 0]
		n := render_canonical(sql_query_impl([h, cx.mk_string('SELECT count(*) AS n FROM t')]))
		assert n.contains('3200'), n
	}
}

// db_access.md §3: a statement that reaches a handle another thread closed
// answers `unknown sql handle N` (CXER1120), the use after close, and never
// runs on the closed connection. Four threads read one handle until the main
// thread closes it: every answer is the row or that refusal.
fn closing_handle_worker(h cx.Node, want string, refusal string) (int, int) {
	mut ok := 0
	for _ in 0 .. 1000000 {
		got := render_canonical(sql_query_impl([h, cx.mk_string('SELECT w FROM t')]))
		if got == want {
			ok++
			continue
		}
		return ok, if got.contains(refusal) { 0 } else { 1 }
	}
	return ok, 1
}

fn test_a_statement_after_another_threads_close_answers_unknown_handle() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (w TEXT)')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t VALUES (?)'), cx.mk_string('x')])
		want := render_canonical(sql_query_impl([h, cx.mk_string('SELECT w FROM t')]))
		assert want.contains('x') && !want.contains('err'), want
		id := sql_handle_of(h) or { panic('no handle') }
		refusal := 'unknown sql handle ${id}'
		mut ts := []thread (int, int){}
		for _ in 0 .. 4 {
			ts << spawn closing_handle_worker(h, want, refusal)
		}
		// the main thread reads too while the workers start, then closes
		for _ in 0 .. 200 {
			assert render_canonical(sql_query_impl([h, cx.mk_string('SELECT w FROM t')])) == want
		}
		sql_close_impl([h])
		for t in ts {
			ok, bad := t.wait()
			assert bad == 0
			assert ok > 0
		}
		after := render_canonical(sql_query_impl([h, cx.mk_string('SELECT w FROM t')]))
		assert after.contains(refusal), after
	}
}

// cx-platform-connector#61 (S9), cx-private#1923: a database file the sqlite
// engine creates takes 8 KB pages on a box whose memory page is larger than
// 4 KB (16 KB on Apple Silicon); SQLite's default is 4 KB. Every commit writes
// and syncs whole pages: 500 transactions of 200 rows wrote 106 MB on 16 KB
// pages, 62 MB on 8 KB ones, and waited 42 ms against 31 ms (Python's sqlite3,
// on 4 KB pages: 30 ms). A database that exists keeps its own page size, a
// VACUUM included; a box whose memory page is 4 KB keeps SQLite's default.
fn C.getpagesize() int

fn page_size_test_path(name string) string {
	dir := os.join_path(os.temp_dir(), 'cxdb-page-size-${os.getpid()}')
	os.mkdir_all(dir) or {}
	p := os.join_path(dir, name)
	os.rm(p) or {}
	return p
}

fn page_size_of(h cx.Node) string {
	rows := sql_query_impl([h, cx.mk_string('PRAGMA page_size')]).element()
	return rows.items[0].element().items[0].element().items[0].scalar_node().value.string_value()
}

fn test_a_new_sqlite_database_takes_8_kb_pages_where_the_memory_page_is_larger_than_4_kb() {
	$if cx_db_sqlite ? {
		shown := if C.getpagesize() > 4096 { '8192' } else { '4096' }
		fresh := page_size_test_path('fresh.db')
		c := new_sqlite_conn('sqlite://${fresh}') or { panic(err) }
		h := sql_register(c, fresh)
		sql_query_impl([h, cx.mk_string('PRAGMA journal_mode=WAL')])
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)')])
		sql_exec_impl([h, cx.mk_string('INSERT INTO t (v) VALUES (?)'), cx.mk_string('a')])
		assert page_size_of(h) == shown
		sql_close_impl([h])
		// an existing database keeps the page size it was made with
		old := page_size_test_path('old.db')
		c1 := new_sqlite_conn('sqlite://${old}') or { panic(err) }
		h1 := sql_register(c1, old)
		sql_query_impl([h1, cx.mk_string('PRAGMA page_size=4096')])
		sql_exec_impl([h1, cx.mk_string('CREATE TABLE t (v TEXT)')])
		assert page_size_of(h1) == '4096'
		sql_close_impl([h1])
		c2 := new_sqlite_conn('sqlite://${old}') or { panic(err) }
		h2 := sql_register(c2, old)
		sql_exec_impl([h2, cx.mk_string('VACUUM')])
		assert page_size_of(h2) == '4096'
		sql_close_impl([h2])
		// a program's own page_size before its first table is its own
		mine := page_size_test_path('mine.db')
		c3 := new_sqlite_conn('sqlite://${mine}') or { panic(err) }
		h3 := sql_register(c3, mine)
		sql_query_impl([h3, cx.mk_string('PRAGMA page_size=16384')])
		sql_exec_impl([h3, cx.mk_string('CREATE TABLE t (v TEXT)')])
		assert page_size_of(h3) == '16384'
		sql_close_impl([h3])
	}
}

// cx-private#2022 — under `-d cx_db_lazy` the postgres and mysql engines link nothing of libpq
// or libmysqlclient: each library is loaded on its engine's first open, so a program that never
// opens a postgres or mysql URL never maps either (in cx-columnar, ~5 MB of a hello world's
// peak RSS). No server is needed: the open below fails to connect (port 1), after the load.
fn test_a_lazy_build_loads_libpq_on_its_first_postgres_open() {
	$if cx_db_lazy ? {
		$if cx_db_pg ? {
			assert !pq_lib_loaded(), 'libpq was loaded before any postgres open'
			new_pg_conn('postgres://u:p@127.0.0.1:1/db?connect_timeout=2') or {
				assert !err.msg().contains('cannot load'), err.msg()
			}
			assert pq_lib_loaded(), 'the first postgres open did not load libpq'
		}
	}
}

fn test_a_lazy_build_loads_libmysqlclient_on_its_first_mysql_open() {
	$if cx_db_lazy ? {
		$if cx_db_mysql ? {
			assert !mysql_lib_loaded(), 'libmysqlclient was loaded before any mysql open'
			new_mysql_conn('mysql://u:p@127.0.0.1:1/db') or {
				assert !err.msg().contains('cannot load'), err.msg()
			}
			assert mysql_lib_loaded(), 'the first mysql open did not load libmysqlclient'
		}
	}
}

// The library a lazy build loads: $CX_LIBPQ / $CX_LIBMYSQLCLIENT when set, else the path the
// build named (`-d cx_libpq=` / `-d cx_libmysqlclient=`), else the library's own soname.
fn test_a_lazy_build_takes_the_library_path_from_the_environment_first() {
	$if cx_db_lazy ? {
		$if cx_db_pg ? {
			os.setenv('CX_LIBPQ', '/x/libpq-under-test', true)
			assert pq_lib_path() == '/x/libpq-under-test'
			os.unsetenv('CX_LIBPQ')
			assert pq_lib_path() != ''
		}
		$if cx_db_mysql ? {
			os.setenv('CX_LIBMYSQLCLIENT', '/x/libmysqlclient-under-test', true)
			assert mysql_lib_path() == '/x/libmysqlclient-under-test'
			os.unsetenv('CX_LIBMYSQLCLIENT')
			assert mysql_lib_path() != ''
		}
	}
}

// cx-private#2022 — cx-platform-store's SQL-server substrate opens its postgres and mysql
// connections through these public entries (no driver of its own), so the store's opens load
// the libraries exactly as $sql-open's do: on a lazy build, at the first open and not before.
fn test_the_public_entries_open_through_the_engines() {
	$if cx_db_pg ? {
		if c := pg_open('postgres://u:p@127.0.0.1:1/db?connect_timeout=2') {
			mut open := c
			open.shutdown()
		} else {
			assert !err.msg().contains('cannot load'), err.msg()
		}
		assert pq_lib_loaded()
	}
	$if cx_db_mysql ? {
		if c := mysql_open('127.0.0.1', 1, 'u', 'p', 'db') {
			mut open := c
			open.shutdown()
		} else {
			assert !err.msg().contains('cannot load'), err.msg()
		}
		assert mysql_lib_loaded()
	}
}

// ── https://github.com/cx-home/cx-platform-reference/issues/15: `@changes` answers no [result] ──
//
// The CSV -> sqlite load (cx-platform-reference bulk-load/load.cx, RULING
// BAR-15-TARGET (b)) runs a row as
//
//   [+ $k [$sql-exec $db sql-one $m.id … $m.updated_at]@changes]
//
// and reads one attribute of the [result changes=… last-rowid=…] answer, which
// it then drops: the element and its two attributes were about 200 B of the
// row's bytes, a third of what the load allocated a row and so of its
// collections. Asked for one attribute (code.Ring2AttrBuiltin), sql-exec on a
// sqlite connection answers it from the run: per 1,000 rows the `@changes` read
// allocates at most 128 B a row more than the same loop with no statement at all
// (`[+ $k 1]`; the element alone was ~200 B).
fn r15_prog(rows int, step string) string {
	return "[?const ins 'INSERT INTO t VALUES (?, ?)']\n" +
		"[?def rows impure (\$db \$rs) [?reduce \$rs [using [?fn (\$k \$m) ${step}]] [init 0]]]\n" +
		"[?let [= \$db [\$sql-open 'sqlite://:memory:']]\n" +
		"      [= \$t [\$sql-exec \$db 'CREATE TABLE t (id TEXT, v TEXT)']]\n" +
		"  [\$rows \$db [?to-array [?for [in \$i [\$range 1 ${rows}]] [yield {id: 'a', v: 'b'}]]]]]"
}

// r15_per_1000 is the bytes 1,000 more rows of the program allocate (a run of
// 2,000 rows less a run of 1,000), and the 2,000-row run's answer.
fn r15_per_1000(step string) (i64, string) {
	code.eval_code('', r15_prog(1000, step), 'cx') or { panic(err.msg()) } // warm
	a0 := gc_total_allocated()
	code.eval_code('', r15_prog(1000, step), 'cx') or { panic(err.msg()) }
	a1 := gc_total_allocated()
	out := code.eval_code('', r15_prog(2000, step), 'cx') or { panic(err.msg()) }
	a2 := gc_total_allocated()
	return i64(a2 - a1) - i64(a1 - a0), out.trim_space()
}

fn test_an_exec_read_for_its_changes_builds_no_result_element() {
	$if cx_db_sqlite ? {
		os.setenv('CX_NATIVE', '0', true)
		code.caps_set_all()
		code.effects_trace_disable()
		sql_ring2_register()
		code.ring2_registry_seal()
		attr, oa := r15_per_1000('[+ \$k [\$sql-exec \$db ins \$m.id \$m.v]@changes]')
		bare, ob := r15_per_1000('[+ \$k 1]')
		// the changes summed are the rows inserted
		assert oa == '2000', oa
		assert ob == '2000', ob
		// the err path and last-rowid answer as the element's attributes do
		_, ol := r15_per_1000('[\$sql-exec \$db ins \$m.id \$m.v]@last-rowid')
		assert ol == '2000', ol
		_, oe := r15_per_1000('[+ \$k [\$sql-exec \$db \'INSERT INTO nope VALUES (?)\' \$m.id]@changes]')
		assert oe.contains('err'), oe
		println('per 1,000 rows: @changes read ${attr} B, no statement ${bare} B')
		// RED before: the @changes read builds the [result] element (~200 B a row)
		assert attr - bare < 128 * 1000, '@changes read ${attr} B per 1,000 rows against ${bare} B with no statement'
	}
}

// ── https://github.com/cx-home/cx-platform-reference/issues/15: a COMPILED step's `@changes` answers no [result] ──
//
// The load's batch rows fold each 10,000-row chunk (an array) with
// [?reduce $rs [using [?fn ($k $m) [+ $k [$sql-exec …]@changes]]]]. A step whose
// statement is a literal compiles (compiled_effects.v: an impure native's call is
// a call_e, made and logged by the run), and the whole fold runs compiled — where
// the call_e's `@changes` read took the [result] element sql_exec_impl builds
// and read the attribute off it: the one-attribute answer the walker asks for
// (test above) was the walker's alone. Here the same per-1,000-row bound with the
// statement written in place, so the step runs compiled; and a step that refuses
// after its statement (its cast) bails, and the walker's re-run answers the
// logged attribute without acting again: every row inserted once, the refusal
// the walker's.
fn r15c_prog(rows int, step string) string {
	return "[?def rows impure (\$db \$rs) [?reduce \$rs [using [?fn (\$k \$m) ${step}]] [init 0]]]\n" +
		"[?let [= \$db [\$sql-open 'sqlite://:memory:']]\n" +
		"      [= \$t [\$sql-exec \$db 'CREATE TABLE t (id TEXT, v TEXT)']]\n" +
		"      [= \$n [\$rows \$db [?to-array [?for [in \$i [\$range 1 ${rows}]] [yield {id: [\$string \$i], v: 'b'}]]]]]\n" +
		"      [= \$c [\$first [\$sql-query \$db 'SELECT count(*) AS n FROM t']/row/n]]\n" +
		"  (\$n, \$c)]"
}

fn r15c_per_1000(step string) (i64, string) {
	code.eval_code('', r15c_prog(1000, step), 'cx') or { panic(err.msg()) } // warm
	a0 := gc_total_allocated()
	code.eval_code('', r15c_prog(1000, step), 'cx') or { panic(err.msg()) }
	a1 := gc_total_allocated()
	out := code.eval_code('', r15c_prog(2000, step), 'cx') or { panic(err.msg()) }
	a2 := gc_total_allocated()
	return i64(a2 - a1) - i64(a1 - a0), out.trim_space()
}

fn test_a_compiled_step_reads_changes_without_a_result_element() {
	$if cx_db_sqlite ? {
		os.setenv('CX_NATIVE', '0', true)
		code.caps_set_all()
		code.effects_trace_disable()
		sql_ring2_register()
		code.ring2_registry_seal()
		ins := "'INSERT INTO t VALUES (?, ?)'"
		attr, oa := r15c_per_1000('[+ \$k [\$sql-exec \$db ${ins} \$m.id \$m.v]@changes]')
		bare, ob := r15c_per_1000('[+ \$k [\$count (\$m.id, \$m.v)] -1]')
		assert oa == "(2000, '2000')", oa
		assert ob == "(2000, '0')", ob
		_, ol := r15c_per_1000('[\$sql-exec \$db ${ins} \$m.id \$m.v]@last-rowid')
		assert ol == "(2000, '2000')", ol
		// a bail after the statement: row 7's cast refuses; the re-run answers
		// rows 1..7's logged @changes, inserts nothing twice, and the fold ends
		// with the walker's err
		_, ob2 := r15c_per_1000('[+ \$k [\$sql-exec \$db ${ins} \$m.id \$m.v]@changes [cast [?if [= \$m.id \'7\'] [then \'x\'] [else \'0\']] :int]]')
		assert ob2.starts_with('([err code=cx-err:CXER0290 ') && ob2.ends_with(", '7')"), ob2
		_, oe := r15c_per_1000('[+ \$k [\$sql-exec \$db \'INSERT INTO nope VALUES (?)\' \$m.id]@changes]')
		assert oe.contains('err') && oe.contains('CXER1120'), oe
		println('compiled step, per 1,000 rows: @changes read ${attr} B, no statement ${bare} B')
		if nf := os.getenv_opt('R15_NUMS') {
			os.write_file(nf, 'compiled step, per 1,000 rows: @changes read ${attr} B, no statement ${bare} B\n') or {}
		}
		// RED before: the compiled call_e's @changes read builds the [result] element:
		// 430,028 B against 341,028 (+89 B a row) on core c82d9cc1; 214,028 B with
		// the attribute asked (-127 B a row): the step allocates less than the
		// no-statement step's two-item sequence
		assert attr < bare, 'compiled @changes read ${attr} B per 1,000 rows against ${bare} B with no statement'
	}
}

// ── https://github.com/cx-home/cx-platform-connector/issues/61 (DESIGN-61 E1): named rows bound in place ──
//
// A named [$sql-exec-many] call (db_access.md §7.5) of rows that read the
// same fields, in the same order, as its first row binds each value at the
// position computed once for the first row, straight from the row's node:
// 2,000 rows of one shape allocate no more than 200 do (before: one
// []SqlNamedField a row, a name match and a placeholder scan a field). A row
// of another shape takes the by-name path and answers what it answered.
fn e1_named_rows(from int, to int) cx.Node {
	mut rows := []cx.Node{cap: to - from + 1}
	for i in from .. to + 1 {
		rows << cx.mk_element(cx.Element{
			name:  'row'
			items: [
				cx.mk_element(cx.Element{
					name:  'id'
					items: [cx.mk_int(i)]
				}),
				cx.mk_element(cx.Element{
					name:  'v'
					items: [cx.mk_string('v${i}')]
				}),
				cx.mk_element(cx.Element{
					name:  'n'
					items: [if i % 2 == 0 { cx.mk_null() } else { cx.mk_string('n') }]
				}),
			]
		})
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_arr__'
		items: rows
	})
}

fn e1_row(names []string, vals []cx.Node) cx.Node {
	mut items := []cx.Node{}
	for i, nm in names {
		items << cx.mk_element(cx.Element{
			name:  nm
			items: [vals[i]]
		})
	}
	return cx.mk_element(cx.Element{
		name:  'row'
		items: items
	})
}

fn e1_arr(rows []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_arr__'
		items: rows
	})
}

// e1_bytes is what one named call of `rows` allocates
fn e1_bytes(h cx.Node, stmt cx.Node, rows cx.Node) (u64, cx.Node) {
	a0 := gc_total_allocated()
	r := sql_exec_many_impl([h, stmt, rows])
	return gc_total_allocated() - a0, r
}

fn test_named_rows_of_one_shape_bind_in_place() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		defer {
			sql_close_impl([h])
		}
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (id INTEGER, v TEXT, n TEXT)')])
		// the placeholders in another order than the fields
		stmt := cx.mk_string('INSERT INTO t (n, v, id) VALUES (:n, :v, :id)')
		small := e1_named_rows(1, 200)
		big := e1_named_rows(1001, 3000)
		e1_bytes(h, stmt, e1_named_rows(5001, 5200)) // warm: the statement cached
		mut bs := u64(0)
		mut bb := u64(0)
		for _ in 0 .. 3 {
			sql_exec_impl([h, cx.mk_string('DELETE FROM t')])
			b1, r1 := e1_bytes(h, stmt, small)
			b2, r2 := e1_bytes(h, stmt, big)
			assert render_canonical(r1).contains('changes=200'), render_canonical(r1)
			assert render_canonical(r2).contains('changes=2000'), render_canonical(r2)
			bs = if bs == 0 || b1 < bs { b1 } else { bs }
			bb = if bb == 0 || b2 < bb { b2 } else { bb }
		}
		// every value bound at its own placeholder
		got := sql_query_impl([h, cx.mk_string("SELECT count(*) AS c, sum(id) AS s, sum(v = 'v' || id) AS vv, sum(n IS NULL) AS nn, sum(typeof(id) = 'integer') AS ii FROM t")])
		cells := got.element().items[0].element().items.map(it.element().items[0].scalar_node().value.string_value())
		assert cells == ['2200', '4021100', '2200', '1100', '2200'], '${cells}'
		per := (i64(bb) - i64(bs)) / 1800
		println('E1 named sql-exec-many: 200 rows ${bs} B, 2,000 rows ${bb} B (${per} B a row)')
		// RED before: one []SqlNamedField a row (3 fields) and the call's row list
		assert i64(bb) - i64(bs) < 1800, '2,000 named rows allocate ${bb} B against ${bs} B for 200 (${per} B a row)'

		// a row of another shape (its fields in another order, a field
		// fewer) takes the by-name path: bound by name, or refused as before
		sql_exec_impl([h, cx.mk_string('DELETE FROM t')])
		r1 := e1_row(['id', 'v', 'n'], [cx.mk_int(1), cx.mk_string('v1'), cx.mk_null()])
		r2 := e1_row(['id', 'v', 'n'], [cx.mk_int(2), cx.mk_string('v2'), cx.mk_string('n')])
		r3 := e1_row(['id', 'v', 'n'], [cx.mk_int(3), cx.mk_string('v3'), cx.mk_null()])
		r4 := e1_row(['v', 'n', 'id'], [cx.mk_string('v4'), cx.mk_string('m'), cx.mk_int(4)])
		rm := sql_exec_many_impl([h, stmt, e1_arr([r1, r2, r3, r4])])
		assert render_canonical(rm).contains('changes=4'), render_canonical(rm)
		got2 := render_canonical(sql_query_impl([h, cx.mk_string('SELECT id, v, n FROM t WHERE id = 4')]))
		assert got2.contains('v4') && got2.contains('m'), got2
		short := e1_row(['id', 'v'], [cx.mk_int(3), cx.mk_string('v3')])
		rsb := render_canonical(sql_exec_many_impl([h, stmt, e1_arr([r1, r2, short])]))
		assert rsb.contains('CXER0100') && rsb.contains('row 3: no field names the placeholder :n'), rsb
		bad := e1_row(['id', 'v', 'n'], [cx.mk_int(2), cx.mk_float(1.5), cx.mk_null()])
		rb := render_canonical(sql_exec_many_impl([h, stmt, e1_arr([r1, bad, r3])]))
		assert rb.contains('CXER0100') && rb.contains('row 2: field v is not a string or int scalar'), rb
		dup := e1_row(['id', 'v', 'id'], [cx.mk_int(2), cx.mk_string('v2'), cx.mk_int(2)])
		rd := render_canonical(sql_exec_many_impl([h, stmt, e1_arr([r1, dup])]))
		assert rd.contains('CXER0100') && rd.contains('row 2: field id appears twice'), rd
		// refused calls ran no row
		after := sql_query_impl([h, cx.mk_string('SELECT count(*) AS c FROM t')])
		assert after.element().items[0].element().items[0].element().items[0].scalar_node().value.string_value() == '4'
	}
}

// ── every verb the dispatch answers is registered impure
// (https://github.com/cx-home/cx-platform-db/issues/19) ──
//
// A Ring-2 verb the pack does not register impure reads as PURE to the purity
// checker and to the compiled tree: an impure def's run there makes the call
// unlogged, and when the run bails the walker runs the body again — the verb
// acts twice. sql-exec-many (#18) shipped unregistered: a connector page was
// written two and three times, and with a key the second write was refused
// UNIQUE on row 1. The names are read from the dispatch arms in the source, so
// a verb added later without its registration is red here.
fn db_dispatch_verbs() []string {
	mut out := []string{}
	dir := os.dir(@FILE)
	for f in ['sql.v', 'redis_d_cx_db_redis.v'] {
		src := os.read_file(os.join_path(dir, f)) or { panic('read ${f}: ${err}') }
		for line in src.split_into_lines() {
			t := line.trim_space()
			if !(t.starts_with("'sql-") || t.starts_with("'redis-")) || !t.contains("' { return ") {
				continue
			}
			out << t.all_after("'").all_before("'")
		}
	}
	return out
}

fn test_every_dispatched_verb_is_registered_impure() {
	sql_ring2_register()
	verbs := db_dispatch_verbs()
	for want in ['sql-open', 'sql-exec', 'sql-exec-many', 'sql-query', 'sql-close', 'redis-open',
		'redis-cmd', 'redis-close'] {
		assert want in verbs, 'the dispatch scan missed ${want}'
	}
	for v in verbs {
		if v == 'sql-page-rows' {
			// it reads an element and answers a number: no handle, no effect
			assert !code.builtin_is_impure(v), '${v} has no effect'
			continue
		}
		assert code.builtin_is_impure(v), '${v} is answered by the db dispatch but not registered impure: a compiled impure def runs it unlogged and a bail runs it again'
	}
}

// ── a page's act: [$sql-page-rows ACT NEEDLES] and [$sql-exec-page … ACT]
// (https://github.com/cx-home/cx-platform-connector/issues/61, db_access.md
// §7.6 / §7.7) ──

fn p61_act(head []cx.Node, rows []cx.Node) cx.Node {
	mut items := head.clone()
	items << rows
	return cx.mk_element(cx.Element{
		name:  'do'
		items: items
	})
}

fn p61_needles(nds []string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: nds.map(cx.mk_string(it))
	})
}

fn p61_rows(act cx.Node, nds []string) i64 {
	r := sql_page_rows_impl([act, p61_needles(nds)])
	assert r.is_scalar_node() && r.scalar_value().is_int(), render_canonical(r)
	return r.scalar_value().int_value()
}

// the six needles a connector asks a kept write for
const p61_six = ['://', 'handle:', 'handle:orders/db-url', '\r', '\n', '\0']

struct P61Draw {
mut:
	seed u32
}

fn (mut g P61Draw) next(n int) int {
	g.seed = g.seed * 1664525 + 1013904223
	return int((g.seed >> 8) % u32(n))
}

// page-rows answers what the same needles asked of [$string ACT] answer, on
// acts whose values cut every needle at every place: 4,000 acts drawn from the
// needles' own pieces, a fixed seed.
fn test_page_rows_answers_as_str_contains_over_the_acts_text() {
	mut g := P61Draw{
		seed: 61
	}
	pieces := ['', 'a', ':', '/', '//', ':/', '://', 'h', 'hand', 'le:', 'handle', 'handle:', 'orders/', 'db-url', '\r',
		'x\ny', '\0', '2026-09-13T09:00:00Z', 'o-1', 'é', 'the quick brown fox jumps over the lazy dog']
	mut hits := 0
	mut clean := 0
	for _ in 0 .. 4000 {
		mut rows := []cx.Node{}
		for _ in 0 .. 1 + g.next(4) {
			mut vals := []cx.Node{}
			for _ in 0 .. 2 {
				p := if g.next(3) == 0 { pieces[g.next(pieces.len)] } else { 'v' }
				vals << if g.next(6) == 0 { cx.mk_int(i64(g.next(100000)) - 50) } else { cx.mk_string(p) }
			}
			rows << e1_row(['id', 'at'], vals)
		}
		act := p61_act([cx.mk_string('f/verb')], rows)
		text := code.xpath_string_value(act)
		want := if p61_six.any(text.contains(it)) { i64(0) } else { i64(rows.len) }
		assert p61_rows(act, p61_six) == want, '${render_canonical(act)} text ${text}'
		if want == 0 {
			hits++
		} else {
			clean++
		}
	}
	assert hits > 400 && clean > 400, 'the draw covers both answers: ${hits} / ${clean}'
}

fn test_page_rows_carries_a_needle_over_a_join_and_over_the_buffer() {
	// the join of two values holds the needle and neither value does
	assert p61_rows(p61_act([], [e1_row(['id', 'at'], [cx.mk_string('a:'), cx.mk_string('//b')])]), p61_six) == 0
	assert p61_rows(p61_act([], [e1_row(['id', 'at'], [cx.mk_string('a:'), cx.mk_string('/b')])]), p61_six) == 1
	// an integer's decimal and a value make it: 12 + '3x'
	i12 := p61_act([], [e1_row(['id', 'at'], [cx.mk_int(12), cx.mk_string('3x')])])
	assert p61_rows(i12, ['123x']) == 0
	assert p61_rows(i12, ['124x']) == 1
	assert p61_rows(p61_act([], [e1_row(['id'], [cx.mk_int(-5)])]), ['-5']) == 0
	assert p61_rows(p61_act([], [e1_row(['id'], [cx.mk_int(0)])]), ['0']) == 0
	// the needle at every offset of a text longer than the buffer, whole in
	// one value and cut between two
	for nd in ['://', 'handle:orders/db-url'] {
		for at in sql_scan_buf - 40 .. sql_scan_buf + 40 {
			pad := 'x'.repeat(at)
			a := p61_act([], [e1_row(['id', 'at'], [cx.mk_string(pad + nd + 'tail'), cx.mk_string('y')])])
			assert p61_rows(a, p61_six) == 0, '${nd} at ${at}'
			b := p61_act([], [e1_row(['id', 'at'], [cx.mk_string(pad + nd[..2]), cx.mk_string(nd[2..])])])
			assert p61_rows(b, p61_six) == 0, '${nd} cut at ${at}'
			c := p61_act([], [e1_row(['id', 'at'], [cx.mk_string(pad + nd[..2]), cx.mk_string(' ' + nd[2..])])])
			assert p61_rows(c, p61_six) == 1, 'no ${nd} at ${at}'
		}
	}
	// a needle longer than the buffer carries
	long := 'q'.repeat(sql_scan_needle_max + 9)
	l := p61_act([], [e1_row(['id', 'at'], [cx.mk_string('a' + long[..7]), cx.mk_string(long[7..] + 'b')])])
	assert p61_rows(l, [long]) == 0
	assert p61_rows(l, [long + 'q']) == 1
	assert p61_rows(l, []) == 1
	assert p61_rows(l, ['']) == 0
}

fn test_page_rows_answers_0_for_what_is_not_a_plain_page() {
	row := e1_row(['id'], [cx.mk_string('a')])
	assert p61_rows(p61_act([cx.mk_string('v')], []), p61_six) == 0 // no row
	assert p61_rows(p61_act([], [row, e1_row(['id'], [cx.mk_string('b')])]), p61_six) == 2
	assert p61_rows(p61_act([], [row, cx.mk_element(cx.Element{ name: 'col' })]), p61_six) == 0
	assert p61_rows(row, p61_six) == 0 // a row is not a page
	assert p61_rows(e1_arr([row]), p61_six) == 0
	assert p61_rows(cx.mk_string('a'), p61_six) == 0
	sec := cx.mk_element(cx.Element{ name: '__cx_secret__', items: [cx.mk_string('s')] })
	assert p61_rows(p61_act([], [e1_row(['id'], [sec])]), p61_six) == 0
	for bad in [[row], [row, cx.mk_string('a')]] {
		assert render_canonical(sql_page_rows_impl(bad)).contains('CXER01')
	}
}

fn test_page_rows_builds_no_text() {
	mut rows := []cx.Node{}
	for i in 1 .. 201 {
		rows << e1_row(['id', 'at'], [cx.mk_string('o-${i}'), cx.mk_string('2026-09-13T09:00:00Z')])
	}
	act := p61_act([cx.mk_string('orders-61/add-orders')], rows)
	nds := p61_needles(p61_six)
	mut low := u64(0)
	for _ in 0 .. 5 {
		a0 := gc_total_allocated()
		r := sql_page_rows_impl([act, nds])
		b := gc_total_allocated() - a0
		assert r.scalar_value().int_value() == 200
		low = if low == 0 || b < low { b } else { low }
	}
	println('page-rows over a 200-row act: ${low} B')
	assert low < 1024, 'the act\'s text is about 5 KB; page-rows allocates ${low} B'
}

fn test_exec_page_takes_the_act_as_its_rows() {
	$if cx_db_sqlite ? {
		h := sql_open_memory_for_test()
		defer {
			sql_close_impl([h])
		}
		sql_exec_impl([h, cx.mk_string('CREATE TABLE t (id TEXT PRIMARY KEY NOT NULL, at TEXT NOT NULL)')])
		stmt := cx.mk_string('INSERT INTO t (id, at) VALUES (:id, :at)')
		r := fn (id string, at string) cx.Node {
			return e1_row(['id', 'at'], [cx.mk_string(id), cx.mk_string(at)])
		}
		count := fn [h] () string {
			return sql_query_impl([h, cx.mk_string('SELECT count(*) AS c FROM t')]).element().items[0].element().items[0].element().items[0].scalar_node().value.string_value()
		}
		name := cx.mk_string('f/verb')
		a := render_canonical(sql_exec_page_impl([h, stmt, p61_act([name], [r('1', 'a'), r('2', 'b')])]))
		assert a.contains('changes=2') && a.contains('rows=2'), a
		// rows that do not stand together are the page too
		b := render_canonical(sql_exec_page_impl([h, stmt, p61_act([r('3', 'c'), name], [r('4', 'd')])]))
		assert b.contains('rows=2'), b
		// one row
		c := render_canonical(sql_exec_page_impl([h, stmt, p61_act([name], [r('5', 'e')])]))
		assert c.contains('rows=1'), c
		assert count() == '5'
		// a refused row rolls the page back and is named as a sequence's is
		dup := p61_act([name], [r('6', 'f'), r('1', 'dup')])
		d := render_canonical(sql_exec_page_impl([h, stmt, dup]))
		e := render_canonical(sql_exec_page_impl([h, stmt, e1_arr([r('6', 'f'), r('1', 'dup')])]))
		assert d == e && d.contains('CXER1120') && d.contains('row=2'), d
		assert count() == '5'
		// what is not an act is refused as it was: a lone row, an act of another shape
		for bad in [r('7', 'g'), p61_act([name], []), p61_act([], [r('7', 'g'), cx.mk_element(cx.Element{ name: 'col' })])] {
			x := render_canonical(sql_exec_page_impl([h, stmt, bad]))
			assert x.contains('CXER0100') && x.contains('expects a sequence of parameter rows'), x
		}
		assert count() == '5'
	}
}
