@[has_globals]
module cxdb

import code {
	cap_guard,
	caps_path_guard,
	mk_err,
	mk_err_attrs,
}
import cx
import sync
import sync.stdatomic

// Engine-agnostic SQL surface for the database-access layer (the SQL/relational
// capability of #75). Always compiled; the actual DB engines are gated impls of
// the SqlConn interface (sql_sqlite_d_cx_db_sqlite.v → `-d cx_db_sqlite`,
// sql_pg_d_cx_db_pg.v → `-d cx_db_pg`, …). URL scheme at sql-open selects the
// engine; if the engine isn't built, sql-open errors clearly.
//
//   [$sql-open URL]                -> [sql-db handle=N url=…]
//   [$sql-exec  HANDLE SQL PARAM*] -> [result changes=N last-rowid=M]
//   [$sql-query HANDLE SQL PARAM*] -> [rows [row [<col> 'val'] …] …]
//   [$sql-close HANDLE]            -> null
//
// Result rows come back as CX data (columns in projection order). Values are
// text; typed CX scalars are a follow-up. Computed columns should be AS-aliased.

// SqlResult is the engine-neutral result an engine returns from `run`.
pub struct SqlResult {
pub:
	cols       []string
	rows       [][]string
	changes    int
	last_rowid i64
}

// SqlParam is one bind parameter as it reaches an engine: a string, an int —
// `value` its decimal text, `int_` set and `ival` the integer, which sqlite
// binds as an SQL integer and postgres and mysql as that text, as they bind a
// string — or ABSENT, `[param null=true]`, bound at its position as the
// backend's NULL (db_access.md §7.1, RULED: DBNUL-1).
pub struct SqlParam {
pub:
	value string
	null  bool
	int_  bool
	ival  i64
}

// SqlConn is the common trait every SQL engine implements.
pub interface SqlConn {
mut:
	run(stmt string, params []SqlParam) !SqlResult
	shutdown()
}

@[heap]
struct SqlRegistry {
mut:
	conns   map[int]SqlConn
	next_id int
	// snap: the connections as last published (sql_snap_publish) — held here
	// so the collector sees it; g_sql_snap is its address for the readers
	snap &SqlConnSnap = unsafe { nil }
}

// SqlConnSnap is the registry's connections by id, published whole after each
// open and close (under g_sql_reg_lock) and never changed after: a statement's
// handle lookup (sql_reg_get) reads the published one with an atomic load
// instead of taking the registry's lock and its map on every statement
// (cx-examples#302 #301: a mutex and a map lookup per round trip). A
// connection read from it may be closed by another thread right after, as one
// read under the lock could be (the lock never covered the statement).
@[heap]
struct SqlConnSnap {
	ids   []int
	conns []SqlConn
}

__global (
	g_sql_reg  voidptr
	g_sql_snap u64
)

// sql_snap_publish publishes the registry's connections; the caller holds
// g_sql_reg_lock
fn sql_snap_publish(mut reg SqlRegistry) {
	mut ids := []int{cap: reg.conns.len}
	mut conns := []SqlConn{cap: reg.conns.len}
	for id, c in reg.conns {
		ids << id
		conns << c
	}
	s := &SqlConnSnap{
		ids:   ids
		conns: conns
	}
	reg.snap = s
	stdatomic.store_u64(&g_sql_snap, u64(voidptr(s)))
}

fn sql_reg() &SqlRegistry {
	if g_sql_reg == unsafe { nil } {
		r := &SqlRegistry{
			conns: map[int]SqlConn{}
		}
		g_sql_reg = voidptr(r)
	}
	return unsafe { &SqlRegistry(g_sql_reg) }
}

// sql_scheme extracts the DSN scheme. BOTH standard spellings are recognised
// (#520): the authority form `sqlite:///path` / `postgres://host/db`, and the
// opaque form `sqlite::memory:` / `sqlite:file.db` that every mainstream
// driver accepts for a non-network target. Reading only `://` made
// `sqlite::memory:` — the canonical in-memory DSN — resolve to an EMPTY
// scheme, which then produced the "rebuild with -d cx_db_sqlite" diagnostic:
// a malformed-looking URL sent the reader off to rebuild a binary whose
// engine was present all along.
fn sql_scheme(url string) string {
	if idx := url.index('://') {
		return url[..idx]
	}
	// opaque form: everything before the FIRST colon, when there is one and it
	// is not the leading character (a bare `:memory:` carries no scheme).
	if idx := url.index(':') {
		if idx > 0 {
			return url[..idx]
		}
	}
	return ''
}

// sql_known_schemes — the schemes CX has an engine FOR, independent of which
// engines this binary was built with. The split matters for the diagnostic:
// an unknown scheme is a URL mistake, a known scheme without its build define
// is a packaging matter, and no scheme at all is neither.
const sql_known_schemes = ['sqlite', 'postgres', 'postgresql', 'mysql']

fn sql_handle_of(n cx.Node) ?int {
	if n.is_element() && n.element().name == 'sql-db' {
		for a in n.element().attrs {
			if a.name == 'handle' {
				// the handle sql_register made is an int scalar: read it as one
				// (a string image and its parse per statement before)
				if a.value.is_int() {
					return int(a.value.int_value())
				}
				return cx.scalar_value_str_public(a.value).int()
			}
		}
	}
	return none
}

// sql_params converts bind arguments to the engine's parameters. A present
// parameter is a STRING SCALAR, and a non-string value in parameter position
// REFUSES with the parameter named (db_access.md §7.1, tightened per the #524
// owner ruling 2026-07-21) — never the old silent ''-bind (`SELECT ?+?` with
// ints returned 0 and cost real debugging time). An ABSENT one is declared
// `[param null=true]` (RULED: DBNUL-1) and binds the backend's NULL at its
// position; `name=` beside it names it in a refusal and binds nothing, because
// every engine here binds by position.
fn sql_params(args []cx.Node) ![]SqlParam {
	mut p := []SqlParam{cap: args.len}
	for i, a in args {
		if a.is_element() && a.element().name == 'param' {
			p << sql_absent_param(*a.element(), i + 1)!
			continue
		}
		if a.is_scalar_node() && a.scalar_node().value.is_int() {
			n := a.scalar_node().value.int_value()
			p << SqlParam{
				value: n.str()
				int_:  true
				ival:  n
			}
			continue
		}
		v := db_arg_str(a) or { return error(sql_param_kind_msg(i + 1)) }
		p << SqlParam{
			value: v
		}
	}
	return p
}

// sql_param_kind_msg is the refusal of a parameter that is neither a string
// nor an int scalar nor a `[param null=true]` (db_access.md §7.1).
fn sql_param_kind_msg(pos int) string {
	return 'bind parameter ${pos} is not a string or int scalar — parameters are string or int scalars, or [param null=true] for an absent one (db_access.md §7.1); convert explicitly (e.g. [\$concat \'\' \$v])'
}

// sql_params_check is sql_params' refusals, the same ones in the same order,
// without building the parameters: a sqlite connection binds them straight
// from the arguments (bind_nodes; cx-private#1836), so a round trip builds no
// parameter array.
fn sql_params_check(args []cx.Node) ! {
	for i, a in args {
		if a.is_element() && a.element().name == 'param' {
			sql_absent_param(*a.element(), i + 1)!
			continue
		}
		if a.is_scalar_node() && a.scalar_node().value.is_int() {
			continue
		}
		db_arg_str(a) or { return error(sql_param_kind_msg(i + 1)) }
	}
}

// sql_args_plain: every bind argument after the handle and the SQL is a string
// or int scalar — a round trip's usual shape, which sql_params_check passes without a
// refusal or an operand note — read in one loop without its per-argument calls
// (cx-examples#302)
@[inline]
fn sql_args_plain(args []cx.Node) bool {
	for i := 2; i < args.len; i++ {
		if !args[i].is_scalar_node() {
			return false
		}
		v := args[i].scalar_node().value
		if !v.is_string() && !v.is_int() {
			return false
		}
	}
	return true
}

// sql_items_plain is sql_args_plain over one `[$sql-exec-many]` row's
// parameters (every item, none skipped)
@[inline]
fn sql_items_plain(items []cx.Node) bool {
	for a in items {
		if !a.is_scalar_node() {
			return false
		}
		v := a.scalar_node().value
		if !v.is_string() && !v.is_int() {
			return false
		}
	}
	return true
}

// sql_absent_param reads a `[param]` in parameter position: `null=true` and no
// `value=`, or a refusal naming the parameter. The value an absent parameter
// would carry is the one question it answers by having none, so `null=true`
// beside a `value=` is refused rather than either one winning.
fn sql_absent_param(e cx.Element, pos int) !SqlParam {
	shown := if e.has_attr('name') { ' (${e.attr('name')})' } else { '' }
	is_null := if nv := e.attr_val('null') { nv.is_bool() && nv.bool_value() } else { false }
	if !is_null {
		return error('bind parameter ${pos}${shown} is a [param] without null=true — a present parameter is a string scalar, and [param null=true] declares an absent one (db_access.md §7.1)')
	}
	if e.has_attr('value') {
		return error('bind parameter ${pos}${shown} declares null=true beside value= — an absent parameter carries no value (db_access.md §7.1)')
	}
	return SqlParam{
		null: true
	}
}

// THE REGISTRY IS SHARED BY EVERY THREAD (cx-platform-db#10). A `[par k]`
// worker opens, runs and closes its own connection while the others do the
// same, so every read and write of the process-global map, and of next_id, is
// under one lock: unlocked, two workers' opens drew one id or tore the map, and
// workers then ran on each other's connection or on a freed one (SIGSEGV and
// wrong answers from k=8 on in cx-examples' sql-roundtrips-par). Only the map is
// held: a statement runs on its connection outside the lock, so k workers still
// run k statements at once.
const g_sql_reg_lock = sync.new_mutex()

fn sql_reg_get(id int) ?SqlConn {
	p := stdatomic.load_u64(&g_sql_snap)
	if p != 0 {
		snap := unsafe { &SqlConnSnap(voidptr(p)) }
		for i, x in snap.ids {
			if x == id {
				return snap.conns[i]
			}
		}
		return none
	}
	g_sql_reg_lock.lock()
	defer {
		g_sql_reg_lock.unlock()
	}
	reg := sql_reg()
	return reg.conns[id] or { return none }
}

fn sql_reg_take(id int) ?SqlConn {
	g_sql_reg_lock.lock()
	defer {
		g_sql_reg_lock.unlock()
	}
	mut reg := sql_reg()
	conn := reg.conns[id] or { return none }
	reg.conns.delete(id)
	sql_snap_publish(mut reg)
	return conn
}

fn sql_register(conn SqlConn, url string) cx.Node {
	g_sql_reg_lock.lock()
	mut reg := sql_reg()
	id := reg.next_id
	reg.next_id++
	reg.conns[id] = conn
	sql_snap_publish(mut reg)
	g_sql_reg_lock.unlock()
	return cx.mk_element(cx.Element{
		name:  'sql-db'
		attrs: [
			cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(id))
			},
			cx.Attribute{
				name:  'url'
				value: cx.sv_of(url)
			},
		]
	})
}

// sql_stdlib_builtin is routed unconditionally from stdlib_builtin; with no
// engine built, sql-open returns a clear "engine not built" error.
pub fn sql_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	match name {
		'sql-open' { return sql_open_impl(args) }
		'sql-exec' { return sql_exec_impl(args) }
		'sql-exec-many' { return sql_exec_many_impl(args) }
		'sql-exec-page' { return sql_exec_page_impl(args) }
		'sql-page-rows' { return sql_page_rows_impl(args) }
		'sql-query' { return sql_query_impl(args) }
		'sql-close' { return sql_close_impl(args) }
		else { return none }
	}
}

fn sql_open_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-open expects ($url)')
	}
	url, shown := db_url_arg(args[0]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-open expects a url string')
	}
	scheme := sql_scheme(url)
	$if cx_db_sqlite ? {
		if scheme == 'sqlite' {
			if d := cap_guard('write', 'sql open ${shown}') {
				return d
			}
			dbf := url.all_after_first('://')
			if dbf != '' && dbf != ':memory:' {
				if d := caps_path_guard('write', dbf) {
					return d
				}
			}
			conn := new_sqlite_conn(url) or {
				return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${err.msg()}')
			}
			return sql_register(conn, shown)
		}
	}
	$if cx_db_pg ? {
		if scheme == 'postgres' || scheme == 'postgresql' {
			if d := cap_guard('net', 'sql open ${shown}') {
				return d
			}
			conn := new_pg_conn(url) or {
				return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${err.msg()}')
			}
			return sql_register(conn, shown)
		}
	}
	$if cx_db_mysql ? {
		if scheme == 'mysql' {
			if d := cap_guard('net', 'sql open ${shown}') {
				return d
			}
			conn := new_mysql_conn(url) or {
				return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: ${err.msg()}')
			}
			return sql_register(conn, shown)
		}
	}
	// Three distinct conditions, three distinct diagnoses (#520). The single
	// conflated message told a caller with a malformed URL to rebuild their
	// binary, and told a caller on an engine-free build the same thing it
	// told one who simply typo'd a scheme.
	if scheme == '' {
		return mk_err('cx-err:CXER1100',
			'E_STORE_UNRESOLVED_BACKEND: sql-open needs a scheme — write `sqlite:///path/to.db`, `sqlite::memory:`, `postgres://host/db` or `mysql://host/db`; got ${shown}')
	}
	if scheme !in sql_known_schemes {
		return mk_err('cx-err:CXER1100',
			'E_STORE_UNRESOLVED_BACKEND: unknown SQL scheme "${scheme}" in ${shown} (known: ${sql_known_schemes.join(', ')})')
	}
	return mk_err('cx-err:CXER1100',
		'E_STORE_UNRESOLVED_BACKEND: this build carries no ${scheme} engine (scheme is valid; the binary was built without it — rebuild with -d cx_db_sqlite / -d cx_db_pg / -d cx_db_mysql, or check `cx -v` for the engines this binary has) in ${shown}')
}

// sql_run_p runs a statement over parameters the caller already converted
// (sql_exec_impl / sql_query_impl check them first, as an operand error):
// once per round trip, not twice (cx-private#1869).
fn sql_run_p(args []cx.Node, params []SqlParam) !SqlResult {
	id := sql_handle_of(args[0]) or { return error('expected a [sql-db] handle') }
	stmt := db_arg_str(args[1]) or { return error('expected a SQL string') }
	mut conn := sql_reg_get(id) or { return error('unknown sql handle ${id}') }
	return conn.run(stmt, params) or {
		if err is SqlClosedError {
			return error('unknown sql handle ${id}')
		}
		return err
	}
}

// SqlClosedError: the connection was closed by another thread between the
// statement's handle lookup and its run (db_access.md §3) — answered as a use
// after close, `unknown sql handle N`.
struct SqlClosedError {
	Error
}

// sql_run_err is §6 with §6.1 attached: one code for every run-time failure,
// the engine's words as prose, and the backend's own state code beside them as
// an attribute when the backend is what failed (db_state_code.v). An error this
// surface raised itself — unknown handle, operand shape — carries none.
fn sql_run_err(e IError) cx.Node {
	return mk_err_attrs('cx-err:CXER1120', 'E_SQL: ${e.msg()}', db_err_state_attrs(e))
}

fn sql_exec_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-exec expects ($db, $sql, $params…)')
	}
	// §7.1 (#524): a bad bind parameter is an OPERAND error (CXER0100
	// naming the parameter), distinct from an engine fault below.
	if !sql_args_plain(args) {
		sql_params_check(args[2..]) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec ${err.msg()}')
		}
	}
	// cx-private#1836: a sqlite connection answers straight from the
	// statement (exec_node); anything else takes sql_run_p's path
	if id := sql_handle_of(args[0]) {
		if args[1].is_scalar_node() && args[1].scalar_node().value.is_string() {
			if mut conn := sql_reg_get(id) {
				n, ok := sql_exec_fast(mut conn, args[1].scalar_node().value.string_value(),
					args[2..])
				if ok {
					return n
				}
			}
		}
	}
	params := sql_params(args[2..]) or { return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec ${err.msg()}') }
	res := sql_run_p(args, params) or { return sql_run_err(err) }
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

// sql_rows_of reads `[$sql-exec-many]`'s ROWS operand (db_access.md §7.5,
// cx-platform-db#18): a sequence (a `(…)` literal, a [?for]'s answer, an
// iterator) or an array of rows, and each row an array or a sequence of §7.1
// parameters. none for any other shape — code.arg_items is asked only for a
// shape it reads, so a refused operand leaves no operand note behind.
fn sql_rows_of(n cx.Node) ?[]cx.Node {
	if n.is_sequence_node() || n.is_array_node() || n.is_iterator_node()
		|| code.is_sequence_wrapper(n) || (n.is_element() && n.element().name == '__cx_arr__') {
		return code.arg_items(n)
	}
	return none
}

// sql_row_err is a run-time failure of row `row` (1-based) of a
// `[$sql-exec-many]`: §6's err with §6.1's state code, and `row=` beside it.
fn sql_row_err(e IError, row int) cx.Node {
	mut extra := db_err_state_attrs(e)
	extra << cx.Attribute{
		name:  'row'
		value: cx.sv_of(i64(row))
	}
	return mk_err_attrs('cx-err:CXER1120', 'E_SQL: ${e.msg()}', extra)
}

fn sql_many_result(changes i64, last_rowid i64, rows int) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'result'
		attrs: [
			cx.Attribute{
				name:  'changes'
				value: cx.sv_of(changes)
			},
			cx.Attribute{
				name:  'last-rowid'
				value: cx.sv_of(last_rowid)
			},
			cx.Attribute{
				name:  'rows'
				value: cx.sv_of(i64(rows))
			},
		]
	})
}

// sql_exec_many_impl is `[$sql-exec-many HANDLE SQL ROWS]` (db_access.md §7.5,
// cx-platform-db#18): one statement run once a row over a sequence of
// parameter rows, as Python's executemany — the statement prepared once and
// every row bound and stepped here, not one interpreted `$sql-exec` a row.
// Every row's parameters are checked first (§7.1's refusal, its row named),
// so a refused operand runs no row; a row the engine refuses stops the run
// there (sql_row_err, row=K) and the rows before it stay — the verb opens no
// transaction, the caller's BEGIN … COMMIT is the unit.
fn sql_exec_many_impl(args []cx.Node) cx.Node {
	if args.len != 3 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-exec-many expects (\$db, \$sql, \$rows)')
	}
	rows := sql_rows_of(args[2]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many expects a sequence of parameter rows — each row an array of bind parameters (db_access.md §7.5)')
	}
	return sql_exec_many_rows(args, rows)
}

// sql_exec_many_rows is sql_exec_many_impl once its ROWS operand is read.
fn sql_exec_many_rows(args []cx.Node, rows []cx.Node) cx.Node {
	if rows.len > 0 && sql_row_is_named(rows[0]) {
		return sql_exec_many_named(args, rows)
	}
	mut prows := [][]cx.Node{cap: rows.len}
	for k, r in rows {
		items := if r.is_array_node() || code.is_sequence_wrapper(r)
			|| (r.is_element() && r.element().name == '__cx_arr__') {
			code.arg_items(r) or { []cx.Node{} }
		} else if sql_row_is_named(r) {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many row ${k + 1}: a named row beside positional rows — every row of one call is of one form, an array of parameters or a named row (db_access.md §7.5)')
		} else {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many row ${k + 1} is not an array of parameters — each row is an array of bind parameters (db_access.md §7.5)')
		}
		if !sql_items_plain(items) {
			sql_params_check(items) or {
				return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many row ${k + 1}: ${err.msg()}')
			}
		}
		prows << items
	}
	id := sql_handle_of(args[0]) or { return sql_run_err(error('expected a [sql-db] handle')) }
	stmt := db_arg_str(args[1]) or { return sql_run_err(error('expected a SQL string')) }
	mut conn := sql_reg_get(id) or { return sql_run_err(error('unknown sql handle ${id}')) }
	n, ok := sql_exec_many_fast(mut conn, stmt, prows)
	if ok {
		return n
	}
	// any other engine: its run() a row, the changes summed (§7.2's per-engine
	// meaning of changes), the last row's last-rowid
	mut changes := i64(0)
	mut last := i64(0)
	for k, items in prows {
		params := sql_params(items) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many row ${k + 1}: ${err.msg()}')
		}
		res := conn.run(stmt, params) or {
			if err is SqlClosedError {
				return sql_run_err(error('unknown sql handle ${id}'))
			}
			return sql_row_err(err, k + 1)
		}
		changes += res.changes
		last = res.last_rowid
	}
	return sql_many_result(changes, last, prows.len)
}

// sql_exec_page_impl is `[$sql-exec-page HANDLE SQL ROWS]` (db_access.md
// §7.6, https://github.com/cx-home/cx-platform-db/issues/20): one page of rows
// written in its own transaction in one call. It begins (`BEGIN`, which every
// engine here reads as the start of a transaction), runs `[$sql-exec-many
// HANDLE SQL ROWS]` exactly as that verb runs (its checks, its prepared
// statement, its refusals), and commits; a refusal or a refused row rolls the
// transaction back and answers that refusal as `sql-exec-many` answers it, so
// nothing of the page is written. The answer is `sql-exec-many`'s
// `[result changes=N last-rowid=M rows=K]`. A failed BEGIN or COMMIT answers
// its own §6 err (a refused COMMIT is rolled back). A caller that writes a page with BEGIN / exec-many / COMMIT
// pays three interpreted calls; this is one. ROWS may also be an act, the
// element whose [row] children are the page (sql_act_rows), so a caller that
// holds one selects nothing from it.
fn sql_exec_page_impl(args []cx.Node) cx.Node {
	if args.len != 3 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-exec-page expects (\$db, \$sql, \$rows)')
	}
	if b := sql_page_stmt(args[0], 'BEGIN') {
		return b
	}
	r := if act := sql_act_rows(args[2]) {
		sql_exec_many_rows(args, act)
	} else {
		sql_exec_many_impl(args)
	}
	if code.is_err_value(r) {
		if _ := sql_page_stmt(args[0], 'ROLLBACK') {}
		return r
	}
	if e := sql_page_stmt(args[0], 'COMMIT') {
		// a COMMIT the engine refuses (sqlite SQLITE_BUSY) leaves the
		// transaction open: it is rolled back, so nothing of the page is
		// written and the handle is outside a transaction after it
		if _ := sql_page_stmt(args[0], 'ROLLBACK') {}
		return e
	}
	return r
}

// sql_act_rows reads a page's act (db_access.md §7.6,
// https://github.com/cx-home/cx-platform-connector/issues/61): an element whose
// element children are all named `row`, at least one, beside nothing but
// scalars and text (the act's own name). It answers its rows; none for any
// other operand, which is read as [$sql-exec-many]'s ROWS. The rows are the
// element's own items where they stand together at its end (an act's usual
// shape): nothing is copied.
fn sql_act_rows(n cx.Node) ?[]cx.Node {
	if !n.is_element() || code.is_sequence_wrapper(n) {
		return none
	}
	el := n.element()
	if el.name.starts_with('__cx_') {
		return none
	}
	mut rows := 0
	mut first := 0
	for i in 0 .. el.items.len {
		it := unsafe { &cx.Node(el.items.data) + i }
		if it.nkind == .element {
			if !sql_is_row(it) {
				return none
			}
			if rows == 0 {
				first = i
			}
			rows++
		} else if !it.is_scalar_node() && !it.is_text_node() {
			return none
		}
	}
	if rows == 0 {
		return none
	}
	if first + rows == el.items.len {
		return unsafe { el.items[first..] }
	}
	mut out := []cx.Node{cap: rows}
	for it in el.items {
		if it.is_element() {
			out << it
		}
	}
	return out
}

// sql_el is an element node's payload read in place: the payload is a union,
// so its address is that of the one member the kind names. nil for any other
// kind, and for an element with no items of its own, whose items (if it has
// any) are its flat twin's: node.element() reads that one.
@[inline]
fn sql_el(n &cx.Node) &cx.Element {
	if n.nkind != .element {
		return unsafe { nil }
	}
	p := unsafe { *(&&cx.Element(&n.u)) }
	if isnil(p) || p.items.len == 0 {
		return unsafe { nil }
	}
	return p
}

// sql_is_row: an element named `row`
@[inline]
fn sql_is_row(n &cx.Node) bool {
	mut p := sql_el(n)
	if isnil(p) {
		p = n.element()
	}
	if p.name.len != 3 {
		return false
	}
	s := p.name.str
	return unsafe { s[0] == `r` && s[1] == `o` && s[2] == `w` }
}

// sql_page_rows_impl is `[$sql-page-rows ACT NEEDLES]` (db_access.md §7.7,
// https://github.com/cx-home/cx-platform-connector/issues/61): the number of
// rows of a page's act, or 0 when ACT is not one (sql_act_rows' shape) or its
// text holds one of NEEDLES. The text is `[$string ACT]`'s: every scalar and
// text leaf in document order with nothing between two of them, so a needle
// that begins in one value and ends in the next is found. It is never built:
// the leaves pass through a fixed buffer whose tail, one byte short of the
// longest needle, is carried over. A leaf whose text this walk does not read
// (a secret, a sequence, an array) answers 0 as well: 0 says "not shown plain",
// and the caller decides on the text itself. It has no effect and takes no
// handle, so a caller asks it before the statement's own envelope.
fn sql_page_rows_impl(args []cx.Node) cx.Node {
	if args.len != 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-page-rows expects (\$act, \$needles)')
	}
	needles := sql_rows_of(args[1]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-page-rows expects a sequence of needle strings (db_access.md §7.7)')
	}
	mut scan := SqlNeedleScan{
		needles: []string{cap: needles.len}
	}
	for k, n in needles {
		if !n.is_scalar_node() || !n.scalar_value().is_string() {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-page-rows needle ${k + 1} is not a string (db_access.md §7.7)')
		}
		scan.add(n.scalar_value().string_value())
	}
	if scan.empty || !args[0].is_element() || code.is_sequence_wrapper(args[0]) {
		return cx.mk_int(0)
	}
	el := args[0].element()
	if el.name.starts_with('__cx_') {
		return cx.mk_int(0)
	}
	if scan.longest > sql_scan_needle_max {
		// a needle the fixed buffer cannot carry: the text itself is asked
		text := code.xpath_string_value(args[0])
		for nd in scan.needles {
			if text.contains(nd) {
				return cx.mk_int(0)
			}
		}
		scan = SqlNeedleScan{}
	}
	mut rows := 0
	for i in 0 .. el.items.len {
		it := unsafe { &cx.Node(el.items.data) + i }
		if it.nkind == .element {
			if !sql_is_row(it) {
				return cx.mk_int(0)
			}
			rows++
			p := sql_el(it)
			if !isnil(p) {
				if !scan.fields(p) {
					return cx.mk_int(0)
				}
				continue
			}
		} else if !it.is_scalar_node() && !it.is_text_node() {
			return cx.mk_int(0)
		}
		if !scan.leaf(*it) {
			return cx.mk_int(0)
		}
	}
	if !scan.flush() {
		return cx.mk_int(0)
	}
	return cx.mk_int(rows)
}

const sql_scan_buf = 2048

const sql_scan_needle_max = 512

// sql_scan_unplain: a string scalar whose payload is not its text
const sql_scan_unplain = cx.node_flag_big | cx.node_flag_dec | cx.node_flag_parts | cx.node_flag_oct

// SqlNeedleScan looks for needles in a text handed to it in pieces: `buf[..n]`
// is what is not yet dropped, `at[k]` the place in needle k of the byte it is
// looked for by.
struct SqlNeedleScan {
mut:
	needles []string
	at      []int
	longest int
	empty   bool // an empty needle: every text holds it
	n       int
	buf     [sql_scan_buf]u8
}

// add takes a needle. It is looked for by its rarest byte as text goes: a
// control byte or `/` before a letter, a letter before a digit or the marks a
// date is written with.
fn (mut s SqlNeedleScan) add(nd string) {
	if nd.len == 0 {
		s.empty = true
		return
	}
	mut best := 0
	mut rank := 9
	for i in 0 .. nd.len {
		c := nd[i]
		k := if (c >= `0` && c <= `9`) || c == `:` || c == `-` || c == `.` || c == ` ` {
			3
		} else if c.is_letter() {
			2
		} else {
			1
		}
		if k < rank {
			rank = k
			best = i
		}
	}
	s.needles << nd
	s.at << best
	if nd.len > s.longest {
		s.longest = nd.len
	}
}

// leaf takes the text of `c` as `[$string …]` reads it inside an element;
// false: a needle is in the text, or `c` is of a kind this walk does not read.
fn (mut s SqlNeedleScan) leaf(c cx.Node) bool {
	if c.nkind == .scalar_node && c.skind == .string_type && c.flags & sql_scan_unplain == 0 {
		return s.put(c.string_value())
	}
	match c.kind() {
		.scalar_node {
			v := c.scalar_value()
			if v.is_string() {
				return s.put(v.string_value())
			}
			if v.is_int() {
				return s.put_int(v.int_value())
			}
			return s.put(cx.scalar_value_str_public(v))
		}
		.text_node {
			return s.put(c.text_node().value)
		}
		.element {
			el := c.element()
			if el.name.len == 0 || (el.name[0] == `_` && el.name.starts_with('__cx_')) {
				return false
			}
			if !s.fields(el) {
				return false
			}
			return true
		}
		else {
			return false
		}
	}
}

// fields takes an element's items
fn (mut s SqlNeedleScan) fields(el &cx.Element) bool {
	for i in 0 .. el.items.len {
		it := unsafe { &cx.Node(el.items.data) + i }
		// a field that holds one plain string, a row's usual child, is read in
		// place: nothing is called for it but the copy
		f := sql_el(it)
		if !isnil(f) && f.items.len == 1 && f.name.len > 0 && unsafe { f.name.str[0] } != `_` {
			v := unsafe { &cx.Node(f.items.data) }
			if v.nkind == .scalar_node && v.skind == .string_type && v.flags & sql_scan_unplain == 0 {
				if !s.put(unsafe { *(&string(&v.u)) }) {
					return false
				}
				continue
			}
		}
		if !s.leaf(*it) {
			return false
		}
	}
	return true
}

// put_int takes an integer's decimal text, written into the buffer
fn (mut s SqlNeedleScan) put_int(i i64) bool {
	if i < 0 {
		return s.put(i.str())
	}
	if sql_scan_buf - s.n < 20 && !s.flush() {
		return false
	}
	mut w := 1
	mut t := i
	for t > 9 {
		t /= 10
		w++
	}
	t = i
	for k := s.n + w - 1; k >= s.n; k-- {
		s.buf[k] = u8(t % 10) + `0`
		t /= 10
	}
	s.n += w
	return true
}

@[inline]
fn (mut s SqlNeedleScan) put(t string) bool {
	if t.len <= sql_scan_buf - s.n {
		unsafe { C.memcpy(&u8(&s.buf[0]) + s.n, t.str, t.len) }
		s.n += t.len
		return true
	}
	return s.bytes(t.str, t.len)
}

fn (mut s SqlNeedleScan) bytes(p &u8, len int) bool {
	mut q := unsafe { p }
	mut left := len
	for left > 0 {
		room := sql_scan_buf - s.n
		if room == 0 {
			if !s.flush() {
				return false
			}
			continue
		}
		m := if left < room { left } else { room }
		unsafe {
			vmemcpy(&u8(&s.buf[0]) + s.n, q, m)
			q = q + m
		}
		s.n += m
		left -= m
	}
	return true
}

// flush looks for every needle in the buffer and keeps the tail a needle may
// begin in; false: one is there
fn (mut s SqlNeedleScan) flush() bool {
	b := unsafe { &u8(&s.buf[0]) }
	n := s.n
	for k, nd in s.needles {
		at := s.at[k]
		c := int(nd[at])
		// the byte at `at` of a needle that lies whole in the buffer is in
		// b[at .. n - nd.len + at + 1]
		mut i := at
		end := n - nd.len + at + 1
		for i < end {
			q := unsafe { &u8(C.memchr(b + i, c, usize(end - i))) }
			if isnil(q) {
				break
			}
			i = int(unsafe { q - b })
			if unsafe { vmemcmp(b + i - at, nd.str, nd.len) } == 0 {
				return false
			}
			i++
		}
	}
	keep := if s.longest <= 1 {
		0
	} else if n < s.longest {
		n
	} else {
		s.longest - 1
	}
	if keep > 0 && keep < n {
		unsafe { vmemmove(&u8(&s.buf[0]), b + (n - keep), keep) }
	}
	s.n = keep
	return true
}

// sql_page_stmt runs one parameterless statement of sql_exec_page_impl (BEGIN,
// COMMIT, ROLLBACK) on the handle and answers none when it ran, else the err
// `[$sql-exec HANDLE STMT]` answers for it. No [result] is built for it: on
// sqlite it runs as `[$sql-exec …]@changes` does (sql_exec_attr_fast), on
// another engine through the connection's run().
fn sql_page_stmt(h cx.Node, stmt string) ?cx.Node {
	id := sql_handle_of(h) or { return sql_run_err(error('expected a [sql-db] handle')) }
	mut conn := sql_reg_get(id) or { return sql_run_err(error('unknown sql handle ${id}')) }
	_, n, got := sql_exec_attr_fast(mut conn, stmt, []cx.Node{}, 'changes')
	if got == 1 {
		return none
	}
	if got == 2 {
		return n
	}
	conn.run(stmt, []SqlParam{}) or {
		if err is SqlClosedError {
			return sql_run_err(error('unknown sql handle ${id}'))
		}
		return sql_run_err(err)
	}
	return none
}

// sql_attr_builtin is the db pack's one-attribute answer (code.Ring2AttrBuiltin,
// https://github.com/cx-home/cx-platform-reference/issues/15): `[$sql-exec …]@changes`
// and `@last-rowid` on a sqlite connection answer the attribute from the run,
// no [result] element made (the CSV -> sqlite load reads @changes a row). Every
// other shape runs sql_exec_impl, once, and answers its whole answer, which the
// step reads as always: a bad parameter, an err, another engine, a closed
// handle. Any other verb or attribute: none, nothing run.
fn sql_attr_builtin(name string, args []cx.Node, attr string) ?code.Ring2AttrAnswer {
	if name != 'sql-exec' || (attr != 'changes' && attr != 'last-rowid') {
		return none
	}
	if args.len >= 2 && sql_args_plain(args) && args[1].is_scalar_node()
		&& args[1].scalar_node().value.is_string() {
		if id := sql_handle_of(args[0]) {
			if mut conn := sql_reg_get(id) {
				a, n, got := sql_exec_attr_fast(mut conn,
					args[1].scalar_node().value.string_value(), args[2..], attr)
				if got == 1 {
					return code.Ring2AttrAnswer{
						is_attr: true
						attr:    a
					}
				}
				if got == 2 {
					return code.Ring2AttrAnswer{
						node: n
					}
				}
			}
		}
	}
	return code.Ring2AttrAnswer{
		node: sql_exec_impl(args)
	}
}

fn sql_query_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-query expects ($db, $sql, $params…)')
	}
	// §7.1 (#524): see sql_exec_impl.
	if !sql_args_plain(args) {
		sql_params_check(args[2..]) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-query ${err.msg()}')
		}
	}
	// cx-private#1836 L6: a sqlite connection builds the answer straight
	// from its rows (query_nodes); the handle, the SQL operand and the
	// connection are read exactly as sql_run_p reads them, and anything else
	// takes sql_run_p's path, refusals and all
	if id := sql_handle_of(args[0]) {
		if args[1].is_scalar_node() && args[1].scalar_node().value.is_string() {
			if mut conn := sql_reg_get(id) {
				n, ok := sql_query_fast(mut conn, args[1].scalar_node().value.string_value(),
					args[2..])
				if ok {
					return n
				}
			}
		}
	}
	params := sql_params(args[2..]) or { return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-query ${err.msg()}') }
	res := sql_run_p(args, params) or { return sql_run_err(err) }
	mut row_nodes := []cx.Node{cap: res.rows.len}
	for r in res.rows {
		mut cols := []cx.Node{cap: r.len}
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

fn sql_close_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err('cx-err:CXER0108', 'E_ARG: sql-close expects ($db)')
	}
	id := sql_handle_of(args[0]) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-close expects a [sql-db] handle')
	}
	mut conn := sql_reg_take(id) or { return cx.mk_null() }
	conn.shutdown()
	return cx.mk_null()
}

// db_arg_str reads a string operand at a `$sql-*` / `$redis-*` verb boundary.
// Until RS-24 the two drivers called the store family's `store_arg_str`, a
// same-module call that crossed from cx-platform-db into cx-platform-store —
// against the pin direction (db pins cx-core-code only). The callee's body is
// copied here unchanged, including the `store` / `store-` operand-fault
// labels: a `sql-*` / `redis-*` name never starts `store-`, so the fault's
// written name falls through to the primitive's own leading segment exactly
// as it did before (code.operand_fault_written_name), and no rendered
// diagnostic moves.
fn db_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_node().value
		if v.is_string() {
			return v.string_value()
		}
	}
	code.note_operand_fault('store', 'store-', 'string', n)
	return none
}

// db_url_arg reads a connection URL: a string, or a `[?secret]` wrapping one,
// CONSUMED here — the open is the effect point (RULED: SEC-1, Letter 34.3;
// cxdm.md §12.3). The second value is what a handle or a message may show: the
// URL itself, or '‹redacted›' when it came as a secret, so no handle, refusal
// or capability resource ever carries a credential the program never held.
fn db_url_arg(n cx.Node) ?(string, string) {
	if inner := code.secret_consume(n) {
		u := db_arg_str(inner)?
		return u, '‹redacted›'
	}
	u := db_arg_str(n)?
	return u, u
}

// ── named rows: [$sql-exec-many] bound by name (db_access.md §7.5, RULED:
//    DECIDE-1 (4), cx-platform-connector#61) ─────────────────────────────────
//
// A row may be an element of [NAME VALUE] fields or a map; each field binds the
// statement's :NAME placeholder. sqlite binds through the prepared statement's
// own parameter names (SqliteConn.exec_many_named); postgres and mysql read the
// :name placeholders once a call (sql_named_scan) and run the rewritten text a
// row with the fields laid in its order. Every row is checked before any runs.

// SqlNamedField is one field of a named row: its name and its §7.1 parameter.
struct SqlNamedField {
	name string
	node cx.Node
}

// SqlOperandError is a named-row refusal found where the statement's
// placeholders are known (inside the engine, under its lock): the caller
// answers it CXER0100, as every §7.5 operand refusal.
struct SqlOperandError {
	Error
	text string
}

fn (e SqlOperandError) msg() string {
	return e.text
}

const sql_named_kind_tail = 'is not a string or int scalar — parameters are string or int scalars, or [param null=true] for an absent one (db_access.md §7.1); convert explicitly (e.g. [\$concat \'\' \$v])'

// sql_row_is_named: a ROWS item that is a named row — a map, or an element
// that is neither an array's carrier nor a sequence wrapper nor a [param]
fn sql_row_is_named(r cx.Node) bool {
	if r.is_map_node() {
		return true
	}
	if r.is_element() && !code.is_sequence_wrapper(r) {
		n := r.element().name
		return n != '__cx_arr__' && n != 'param'
	}
	return false
}

// sql_param_ok: `a` is a §7.1 parameter — a string or int scalar, or a
// [param null=true]
fn sql_param_ok(a cx.Node) bool {
	if a.is_element() && a.element().name == 'param' {
		sql_absent_param(*a.element(), 0) or { return false }
		return true
	}
	if a.is_scalar_node() && a.scalar_node().value.is_int() {
		return true
	}
	db_arg_str(a) or { return false }
	return true
}

// sql_named_fields reads row `k` (1-based) of a named call: its fields, each
// value a §7.1 parameter, no name twice. A map's declaration-only entry is no
// field (MSS-4: its value is absent).
fn sql_named_fields(r cx.Node, k int) ![]SqlNamedField {
	mut out := []SqlNamedField{}
	if r.is_map_node() {
		n := r.map_len()
		out = []SqlNamedField{cap: n}
		for i in 0 .. n {
			e := r.map_key_entry_at(i)
			if e.is_decl() {
				continue
			}
			out << SqlNamedField{
				name: e.key_value.string_value()
				node: r.map_value_at(i)
			}
		}
	} else {
		el := r.element()
		out = []SqlNamedField{cap: el.items.len}
		for it in el.items {
			if !it.is_element() {
				return error('row ${k}: a named row\'s every child is one [NAME VALUE] field (db_access.md §7.5)')
			}
			f := it.element()
			if f.items.len != 1 {
				return error('row ${k}: field ${f.name} ${sql_named_kind_tail}')
			}
			out << SqlNamedField{
				name: f.name
				node: f.items[0]
			}
		}
	}
	for i in 0 .. out.len {
		f := out[i]
		for j in 0 .. i {
			if out[j].name == f.name {
				return error('row ${k}: field ${f.name} appears twice — a named row names each field once (db_access.md §7.5)')
			}
		}
		if f.node.is_null() {
			// a bare null field is an absent value: it binds NULL, as
			// [param null=true] does (db_access.md §7.5; db-062)
			out[i] = SqlNamedField{
				name: f.name
				node: sql_null_param
			}
			continue
		}
		if !sql_param_ok(f.node) {
			return error('row ${k}: field ${f.name} ${sql_named_kind_tail}')
		}
	}
	return out
}

// sql_null_param is `[param null=true]`, the §7.1 absent parameter a named
// row's bare null field binds as (db_access.md §7.5) — one node, shared by
// every such field (it is only read).
const sql_null_param = sql_null_param_node()

fn sql_null_param_node() cx.Node {
	return cx.mk_element(cx.Element{
		name:  'param'
		attrs: [
			cx.Attribute{
				name:  'null'
				value: cx.sv_bool(true)
			},
		]
	})
}

// sql_named_match checks row `k`'s fields against the statement's placeholder
// names (distinct): a placeholder with no field, then a field with no
// placeholder, each named.
fn sql_named_match(fields []SqlNamedField, names []string, k int) ! {
	for nm in names {
		mut found := false
		for f in fields {
			if f.name == nm {
				found = true
				break
			}
		}
		if !found {
			return error('row ${k}: no field names the placeholder :${nm} — a named row binds each :name placeholder from its field of that name (db_access.md §7.5)')
		}
	}
	for f in fields {
		if f.name !in names {
			return error('row ${k}: field ${f.name} names no placeholder of the statement — a named row binds every field to the :name placeholder of that name (db_access.md §7.5)')
		}
	}
}

fn sql_named_positional_msg(pos int, shown string) string {
	return 'named rows bind :name placeholders, and placeholder ${pos} of the statement is ${shown} — write every placeholder as :name (db_access.md §7.5)'
}

// SqlNamedScan is a statement's :name placeholders rewritten to an engine's
// own: `text` the statement to run, `names` the distinct names in first-use
// order, `order` the names a row's parameters are laid in (one $k on postgres,
// one ? on mysql, an occurrence).
struct SqlNamedScan {
	text  string
	names []string
	order []string
}

@[inline]
fn sql_ident_start(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c == `_`
}

@[inline]
fn sql_ident_char(c u8) bool {
	return sql_ident_start(c) || (c >= `0` && c <= `9`)
}

// sql_named_scan reads `stmt`'s :name placeholders outside quoted strings
// ('…', with '' and — on mysql — a backslash escaping), quoted identifiers
// ("…", `…`), comments (-- to the line's end, /* … */) and postgres
// dollar-quoted strings ($tag$ … $tag$); `::` (a cast) is never one. A
// positional placeholder (?, ?N, a postgres $N) refuses, named by its position.
fn sql_named_scan(stmt string, pg bool) !SqlNamedScan {
	mut out := []u8{cap: stmt.len + 8}
	mut names := []string{}
	mut order := []string{}
	mut pos := 0
	mut i := 0
	n := stmt.len
	for i < n {
		c := stmt[i]
		if c == `'` || c == `"` || c == `\`` {
			mut j := i + 1
			for j < n {
				if !pg && c == `'` && stmt[j] == `\\` {
					j += 2
					continue
				}
				if stmt[j] == c {
					if j + 1 < n && stmt[j + 1] == c {
						j += 2
						continue
					}
					j++
					break
				}
				j++
			}
			if j > n {
				j = n
			}
			out << stmt[i..j].bytes()
			i = j
			continue
		}
		if c == `-` && i + 1 < n && stmt[i + 1] == `-` {
			j := stmt.index_after("\n", i) or { n }
			out << stmt[i..j].bytes()
			i = j
			continue
		}
		if c == `/` && i + 1 < n && stmt[i + 1] == `*` {
			end := stmt.index_after('*/', i + 2) or { n - 2 }
			j := end + 2
			out << stmt[i..j].bytes()
			i = j
			continue
		}
		if pg && c == `$` && i + 1 < n && (stmt[i + 1] == `$` || sql_ident_start(stmt[i + 1])) {
			// a dollar-quoted string: $tag$ … $tag$
			mut t := i + 1
			for t < n && sql_ident_char(stmt[t]) {
				t++
			}
			if t < n && stmt[t] == `$` {
				tag := stmt[i..t + 1]
				cl := stmt.index_after(tag, t + 1) or { n - tag.len }
				j := cl + tag.len
				out << stmt[i..j].bytes()
				i = j
				continue
			}
		}
		if pg && c == `$` && i + 1 < n && stmt[i + 1] >= `0` && stmt[i + 1] <= `9` {
			mut j := i + 1
			for j < n && stmt[j] >= `0` && stmt[j] <= `9` {
				j++
			}
			pos++
			return error(sql_named_positional_msg(pos, stmt[i..j]))
		}
		if c == `?` {
			mut j := i + 1
			for j < n && stmt[j] >= `0` && stmt[j] <= `9` {
				j++
			}
			pos++
			return error(sql_named_positional_msg(pos, stmt[i..j]))
		}
		if c == `:` {
			if i + 1 < n && stmt[i + 1] == `:` {
				out << `:`
				out << `:`
				i += 2
				continue
			}
			if i + 1 < n && sql_ident_start(stmt[i + 1]) {
				mut j := i + 1
				for j < n && sql_ident_char(stmt[j]) {
					j++
				}
				nm := stmt[i + 1..j]
				pos++
				if names.index(nm) < 0 {
					names << nm
				}
				// one engine placeholder an occurrence on both engines: postgres
				// types each $k by its own context, so a name used in two (an
				// INTEGER column and a ::text cast) cannot share one (42P08)
				order << nm
				if pg {
					out << '$${order.len}'.bytes()
				} else {
					out << `?`
				}
				i = j
				continue
			}
		}
		out << c
		i++
	}
	return SqlNamedScan{
		text:  out.bytestr()
		names: names
		order: order
	}
}

// sql_named_rows_shaped: every row is a named row of `first`'s shape — the
// same field names in the same order, each value a §7.1 parameter or a bare
// null — so it binds at the positions computed for the first row, read
// straight from its node (sql_named_value_at), and no row is refused before
// the engine's (cx-platform-connector#61 E1). It allocates nothing. A map row
// with a declaration-only entry, or any row it answers false for, takes the
// by-name path, which refuses as it always did.
fn sql_named_rows_shaped(first []SqlNamedField, rows []cx.Node) bool {
	for r in rows {
		if r.is_map_node() {
			if r.map_len() != first.len {
				return false
			}
			for j, f in first {
				e := r.map_key_entry_at(j)
				if e.is_decl() || e.key_value.string_value() != f.name
					|| !sql_named_value_ok(r.map_value_at(j)) {
					return false
				}
			}
		} else if r.is_element() && sql_row_is_named(r) {
			el := r.element()
			if el.items.len != first.len {
				return false
			}
			for j, f in first {
				it := el.items[j]
				if !it.is_element() {
					return false
				}
				fe := it.element()
				if fe.name != f.name || fe.items.len != 1 || !sql_named_value_ok(fe.items[0]) {
					return false
				}
			}
		} else {
			return false
		}
	}
	return true
}

@[inline]
fn sql_named_value_ok(v cx.Node) bool {
	return v.is_null() || sql_param_ok(v)
}

// sql_named_value_at is field `j` of a row sql_named_rows_shaped accepted
@[inline]
fn sql_named_value_at(r cx.Node, j int) cx.Node {
	if r.is_map_node() {
		return r.map_value_at(j)
	}
	return r.element().items[j].element().items[0]
}

// sql_exec_many_named is [$sql-exec-many] over named rows (the first row is
// one): every row read and checked, then the engine's run — sqlite's binds by
// name in the engine; any other engine runs the :name-rewritten statement a
// row, its fields laid in the scan's order.
fn sql_exec_many_named(args []cx.Node, rows []cx.Node) cx.Node {
	// rows of the first row's shape bind in place (sqlite); any other call
	// reads every row below and answers as it always did
	if first := sql_named_fields(rows[0], 1) {
		if sql_named_rows_shaped(first, rows) {
			if id := sql_handle_of(args[0]) {
				if stmt := db_arg_str(args[1]) {
					if mut conn := sql_reg_get(id) {
						n, ok := sql_exec_many_shaped_fast(mut conn, stmt, first, rows)
						if ok {
							return n
						}
					}
				}
			}
		}
	}
	mut nrows := [][]SqlNamedField{cap: rows.len}
	for k, r in rows {
		if !sql_row_is_named(r) {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many row ${k + 1}: a positional row beside named rows — every row of one call is of one form, an array of parameters or a named row (db_access.md §7.5)')
		}
		nrows << sql_named_fields(r, k + 1) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many ${err.msg()}')
		}
	}
	id := sql_handle_of(args[0]) or { return sql_run_err(error('expected a [sql-db] handle')) }
	stmt := db_arg_str(args[1]) or { return sql_run_err(error('expected a SQL string')) }
	mut conn := sql_reg_get(id) or { return sql_run_err(error('unknown sql handle ${id}')) }
	n, ok := sql_exec_many_named_fast(mut conn, stmt, nrows)
	if ok {
		return n
	}
	scan := sql_named_scan(stmt, sql_conn_is_pg(conn)) or {
		return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many: ${err.msg()}')
	}
	for k, fields in nrows {
		sql_named_match(fields, scan.names, k + 1) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many ${err.msg()}')
		}
	}
	mut changes := i64(0)
	mut last := i64(0)
	for k, fields in nrows {
		mut items := []cx.Node{cap: scan.order.len}
		for nm in scan.order {
			for f in fields {
				if f.name == nm {
					items << f.node
					break
				}
			}
		}
		params := sql_params(items) or {
			return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many row ${k + 1}: ${err.msg()}')
		}
		res := conn.run(scan.text, params) or {
			if err is SqlClosedError {
				return sql_run_err(error('unknown sql handle ${id}'))
			}
			return sql_row_err(err, k + 1)
		}
		changes += res.changes
		last = res.last_rowid
	}
	return sql_many_result(changes, last, nrows.len)
}
