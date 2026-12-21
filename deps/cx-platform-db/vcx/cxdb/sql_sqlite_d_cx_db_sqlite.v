@[has_globals]
module cxdb

import code {
	mk_err,
}
import cx
import os
import sync

// sqlite engine for the SQL surface (sql.v) — gated `-d cx_db_sqlite`, so the
// default/wasm build never links libsqlite3. Implements the SqlConn trait.
//
// The connection is this file's own `sqlite3*`, driven through libsqlite3's C
// API directly; its header, link and C declarations are
// sql_sqlite_link_d_cx_db_sqlite.v's (cx-platform-db#8: the engine owns its
// link, so it can carry an upstream libsqlite3). The fork's `DB` does not serve here because db_access.md
// §7.1's absent parameter (RULED: DBNUL-1) needs `sqlite3_bind_null` at its
// position, and the fork's only parameterised entry point, `exec_param_many`,
// binds every position with `sqlite3_bind_text` while its connection handle is a
// private field no other module can reach. The statement loop below is that entry
// point's, step for step, with the one bind it could not make.

@[heap]
struct SqliteConn {
mut:
	conn &C.sqlite3 = unsafe { nil }
	// mu: one statement at a time on the connection (db_access.md §3,
	// cx-platform-db#8). A handle is plain data, so `[par]` workers may share
	// one; each run, the item-end commit and the close hold mu for their whole
	// span — the statement cache, the cached statement's binds, steps and
	// reset, and the handle's close never interleave with another thread's.
	// SQLite's own per-call connection mutex is then redundant: the handle is
	// opened SQLITE_OPEN_NOMUTEX (one lock per statement, not one per bind,
	// step and column read).
	mu &sync.Mutex = unsafe { nil }
	// prepared statements by their text, kept across runs and reset after
	// each (cx-private#1869: each run prepared and finalized its statement —
	// a parse every round trip, and on macOS's libsqlite3 a page-cache
	// shrink at every finalize)
	stmts map[string]&SqliteStmt
	// last_text / last_stmt (cx-private#1836): the statement the previous run
	// used, by its text's bytes — a program's statement is one string literal
	// run again and again, so a repeat is found by a pointer compare instead
	// of hashing the SQL text; the cached string keeps those bytes alive
	last_text string
	last_stmt &SqliteStmt = unsafe { nil }
	// the implicit read transaction of a `[par]` worker's share (cx-private#1936,
	// RULED: SQLPAR-1): open, and the worker token it belongs to
	implicit_tx bool
	tx_token    u64
	// the file's journal mode as last read: 0 unknown, 1 WAL, 2 another mode
	wal_state int
}

// SqliteStmt is one cached prepared statement with what its text decides once
// (cx-private#1935, sql-roundtrips): whether it is a plain read (par_read_tx)
// or a PRAGMA, and its column names. Each run classified the text again — a
// lowercased copy of the statement per call — and cloned every column name;
// a statement's text and its readonly flag do not change while it is cached.
@[heap]
struct SqliteStmt {
mut:
	st         &C.sqlite3_stmt = unsafe { nil }
	plain_read bool
	pragma     bool
	cols       []string
	// reprep: the statement's re-prepare count (SQLITE_STMTSTATUS_REPREPARE)
	// when cols was read; -1 before the first read
	reprep int = -1
}

// columns answers the column names of the statement's current program, read
// again only when SQLite has re-prepared it since they were read: a schema
// change (`SELECT *` after an ALTER TABLE ADD COLUMN, a renamed column)
// re-prepares the statement inside sqlite3_step, and every re-prepare counts
// in SQLITE_STMTSTATUS_REPREPARE. Read after the first step answered a row,
// so the names are the row's: read before the step, they were the previous
// program's, and the first query after an ALTER TABLE answered its rows
// without the added column. The count is one field read where comparing the
// names took the connection's mutex per column on every query
// (cx-platform-db#8, cx-examples#301).
fn (mut e SqliteStmt) columns() []string {
	rp := int(C.sqlite3_stmt_status(e.st, sqlite_stmtstatus_reprepare, 0))
	if rp == e.reprep {
		return e.cols
	}
	ncols := C.sqlite3_column_count(e.st)
	mut cols := []string{cap: ncols}
	for i in 0 .. ncols {
		name := unsafe { &u8(C.sqlite3_column_name(e.st, i)) }
		cols << if name != unsafe { nil } { unsafe { tos_clone(name) } } else { '' }
	}
	e.cols = cols
	e.reprep = rp
	return e.cols
}

// sqlite_stmt_cache_max bounds the statement cache; past it the cache is
// emptied (a program issuing that many distinct statement texts builds them).
const sqlite_stmt_cache_max = 64

fn C.sqlite3_clear_bindings(&C.sqlite3_stmt) int

// release_stmt hands a statement back after its run: reset for the next one
// and its parameters unbound (their text is the caller's).
fn release_stmt(st &C.sqlite3_stmt) {
	C.sqlite3_reset(st)
	C.sqlite3_clear_bindings(st)
}

fn C.sqlite3_bind_parameter_count(&C.sqlite3_stmt) i32

fn C.sqlite3_bind_parameter_name(&C.sqlite3_stmt, i32) &char

// sql_no_attrs / sql_no_items / sql_no_cols: the shared empty lists a round trip's answer
// elements carry (cx-private#1836) — an empty `[]T{}` allocates a block even
// at no capacity (the collector's #657 contract), four a SELECT built; an
// append to one reallocates (its capacity is 0), so sharing it is safe
const sql_no_attrs = []cx.Attribute{}
const sql_no_items = []cx.Node{}
const sql_no_cols = []string{}

// SQLITE_STMTSTATUS_REPREPARE: sqlite3_stmt_status's count of a statement's
// re-prepares (SqliteStmt.columns)
const sqlite_stmtstatus_reprepare = 5

// bind_nodes binds a run's parameters straight from the call's arguments
// (cx-private#1836), as run() binds sql_params' SqlParams: `[param null=true]`
// binds NULL at its position, a string scalar its text, an int scalar the SQL
// integer (sql_params_check has refused every other shape). A statement with more parameters than the call
// passes has its bindings cleared first, so a position the call leaves out is
// NULL as after release_stmt; a call that passes them all rebinds every one,
// and the statement is reset only (reset_stmt). The text stays the caller's
// (SQLITE_STATIC) for the run; a stale pointer left bound after it is never
// read — the next run rebinds or clears every position before its step.
fn bind_nodes(st &C.sqlite3_stmt, pargs []cx.Node) int {
	if pargs.len < int(C.sqlite3_bind_parameter_count(st)) {
		C.sqlite3_clear_bindings(st)
	}
	for i, a in pargs {
		rc := if a.is_element() {
			C.sqlite3_bind_null(st, i + 1)
		} else if a.scalar_node().value.is_int() {
			C.sqlite3_bind_int64(st, i + 1, a.scalar_node().value.int_value())
		} else {
			s := a.scalar_node().value.string_value()
			C.sqlite3_bind_text(st, i + 1, &char(s.str), s.len, 0)
		}
		if rc != sqlite_ok {
			return rc
		}
	}
	return sqlite_ok
}

// stmt answers the cached statement for `stmt`, from the cache or freshly
// prepared and classified into it.
fn (mut c SqliteConn) stmt(stmt string) !&SqliteStmt {
	if !isnil(c.last_stmt) && stmt.str == c.last_text.str && stmt.len == c.last_text.len {
		return c.last_stmt
	}
	if e := c.stmts[stmt] {
		c.last_text = stmt
		c.last_stmt = e
		return e
	}
	mut st := &C.sqlite3_stmt(unsafe { nil })
	rc := C.sqlite3_prepare_v2(c.conn, &char(stmt.str), -1, &st, 0)
	if rc != sqlite_ok {
		return c.sqlite_fail(rc, stmt)
	}
	if c.stmts.len >= sqlite_stmt_cache_max {
		c.finalize_all()
	}
	e := &SqliteStmt{
		st:         st
		plain_read: C.sqlite3_stmt_readonly(st) != 0 && sqlite_plain_read_text(stmt)
		pragma:     sqlite_pragma_text(stmt)
	}
	c.stmts[stmt] = e
	c.last_text = stmt
	c.last_stmt = e
	return e
}

fn (mut c SqliteConn) finalize_all() {
	c.last_stmt = unsafe { nil }
	c.last_text = ''
	for _, e in c.stmts {
		C.sqlite3_finalize(e.st)
	}
	c.stmts = map[string]&SqliteStmt{}
}

fn new_sqlite_conn(url string) !SqlConn {
	mut path := url
	// Both DSN spellings (#520): authority form `sqlite:///file.db` and the
	// opaque form `sqlite::memory:` / `sqlite:file.db`. sqlite's own
	// `:memory:` target must survive the strip verbatim.
	if path.starts_with('sqlite://') {
		path = path['sqlite://'.len..]
	} else if path.starts_with('sqlite:') {
		path = path['sqlite:'.len..]
	}
	// cx-platform-db#9: a connection waits for another connection's lock
	// instead of answering SQLITE_BUSY at once — 5,000 ms by default (Python's
	// sqlite3.connect timeout=5.0, go-sqlite3's 5000), `?busy_timeout=<ms>`
	// overrides it (0 = never wait). Any other query key is refused, never
	// read as part of the file name.
	mut busy_ms := 5000
	if qi := path.index('?') {
		query := path[qi + 1..]
		path = path[..qi]
		for kv in query.split('&') {
			k := kv.all_before('=')
			v := kv.all_after_first('=')
			if k == 'busy_timeout' && kv.contains('=') && v.len > 0 && v.bytes().all(it >= `0`
				&& it <= `9`) {
				busy_ms = v.int()
			} else {
				return error('malformed sqlite URL ${url}: the one query parameter is busy_timeout=<milliseconds>, got `${kv}`')
			}
		}
	}
	if path == '' {
		return error('malformed sqlite URL ${url}')
	}
	conn := &C.sqlite3(unsafe { nil })
	// sqlite3_open's flags (read-write, create) plus NOMUTEX: the connection
	// is serialized by SqliteConn.mu, never by SQLite (the struct above)
	rc := C.sqlite3_open_v2(&char(path.str), &conn, sqlite_open_readwrite | sqlite_open_create | sqlite_open_nomutex,
		unsafe { nil })
	if rc != sqlite_ok {
		msg := unsafe { cstring_to_vstring(&char(C.sqlite3_errmsg(conn))) }
		C.sqlite3_close(conn)
		return error_with_code(msg, rc)
	}
	C.sqlite3_busy_timeout(conn, busy_ms)
	sqlite_new_db_page(conn)
	return &SqliteConn{
		conn: conn
		mu:   sync.new_mutex()
	}
}

// sqlite_new_db_page_size answers the page size a database the engine creates
// takes: 8 KB on a box whose memory page is larger than 4 KB (16 KB on Apple
// Silicon), 0 — keep SQLite's default, 4 KB — on any other. Two costs set it:
//   - a commit writes and syncs whole pages, so a larger page makes each sync
//     wait longer (cx-platform-connector#61, S9: 500 transactions of 200 rows,
//     box-p: 188.8 ms on 16 KB pages, 181.3 on 8 KB, 185.3 on 4 KB);
//   - the kernel writes a file through its memory pages, so on 4 KB pages k
//     connections writing their own files spend its time on the memory pages
//     those share (cx-private#1923: sql-roundtrips on [par] workers).
fn sqlite_new_db_page_size() int {
	return if os.page_size() > 4096 { 8192 } else { 0 }
}

// sqlite_new_db_page sets a database the open created — no page yet: a new
// file, or :memory: — to sqlite_new_db_page_size. A database that has pages
// keeps its own page size (PRAGMA page_size would otherwise reach its next
// VACUUM), and a program's own `PRAGMA page_size` before its first table is
// still its own.
fn sqlite_new_db_page(conn &C.sqlite3) {
	ps := sqlite_new_db_page_size()
	if ps == 0 {
		return
	}
	mut st := &C.sqlite3_stmt(unsafe { nil })
	if C.sqlite3_prepare_v2(conn, c'PRAGMA page_count', -1, &st, 0) != sqlite_ok {
		return
	}
	empty := C.sqlite3_step(st) == sqlite_row && C.sqlite3_column_int64(st, 0) == 0
	C.sqlite3_finalize(st)
	if empty {
		q := 'PRAGMA page_size=${ps}'
		C.sqlite3_exec(conn, &char(q.str), unsafe { nil }, unsafe { nil }, unsafe { nil })
	}
}

// sqlite_fail is a failure the engine answered, in the words the fork's
// `error_message` gives it — `<sqlite3_errmsg> (<code>) (<statement>)`, which
// db_access.md §6 pins verbatim — with the result code as §6.1's state code
// (RULED: 1494-a): 1 for SQLITE_ERROR, 19 for SQLITE_CONSTRAINT, published as
// `sqlite=` with the SQLSTATE class beside it (db_state_code.v).
fn (c &SqliteConn) sqlite_fail(rc int, stmt string) SqlBackendError {
	errmsg := unsafe { cstring_to_vstring(&char(C.sqlite3_errmsg(c.conn))) }
	return SqlBackendError{
		backend: 'sqlite'
		state:   if rc != 0 { rc.str() } else { '' }
		message: '${errmsg} (${rc}) (${stmt})'
	}
}

// run executes one statement, both arities through one path (#1503): prepare,
// bind each parameter at its position — `sqlite3_bind_null` for an absent one,
// `sqlite3_bind_text` otherwise — then step until SQLITE_DONE, checking every
// step's result, so a step that answered SQLITE_CONSTRAINT (19) is the CXER1120
// err §6 names and never an empty success. (The fork's bare `exec` breaks its
// loop on any result that is not SQLITE_ROW and answered a REFUSED write as
// `[result changes=0 …]`; its `exec_param_many` checks every step, and this loop
// is that one.) A NULL column reads as '' (db_access.md §7.3).
fn (mut c SqliteConn) run(stmt string, params []SqlParam) !SqlResult {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn == unsafe { nil } {
		return SqlClosedError{}
	}
	mut e := c.stmt(stmt)!
	st := e.st
	defer {
		release_stmt(st)
	}
	c.par_read_tx(e)
	mut rc := 0
	for i, p in params {
		rc = if p.null {
			C.sqlite3_bind_null(st, i + 1)
		} else if p.int_ {
			C.sqlite3_bind_int64(st, i + 1, p.ival)
		} else {
			C.sqlite3_bind_text(st, i + 1, &char(p.value.str), p.value.len, 0)
		}
		if rc != sqlite_ok {
			return c.sqlite_fail(rc, stmt)
		}
	}
	// the names are the program's that answered the first row (columns)
	mut cols := []string{}
	mut ncols := 0
	mut data := [][]string{}
	for {
		rc = C.sqlite3_step(st)
		if sqlite_is_error(rc) {
			return c.sqlite_fail(rc, stmt)
		}
		if rc == sqlite_done {
			break
		}
		if data.len == 0 {
			cols = e.columns()
			ncols = cols.len
		}
		mut row := []string{cap: ncols}
		for i in 0 .. ncols {
			v := unsafe { &u8(C.sqlite3_column_text(st, i)) }
			row << if v != unsafe { nil } { unsafe { tos_clone(v) } } else { '' }
		}
		data << row
	}
	return SqlResult{
		cols:       if data.len > 0 { cols } else { []string{} }
		rows:       data
		changes:    C.sqlite3_changes(c.conn)
		last_rowid: C.sqlite3_last_insert_rowid(c.conn)
	}
}

// query_nodes is run() for `[$sql-query]`, its rows built straight into the
// answer sql_query_impl builds from run()'s SqlResult — `[rows [row [COL
// 'text'] …] …]`, a column's text or '' for NULL — without the [][]string
// rows, the per-row string arrays and the SqlResult between (cx-private#1836
// L6). The statement, its binds, the [par] read transaction, every refusal
// and the reset are run()'s; the change count and last rowid run() reads
// are not part of a query's answer.
fn (mut c SqliteConn) query_nodes(stmt string, pargs []cx.Node) !cx.Node {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn == unsafe { nil } {
		return SqlClosedError{}
	}
	mut e := c.stmt(stmt)!
	st := e.st
	defer {
		C.sqlite3_reset(st)
	}
	c.par_read_tx(e)
	mut rc := bind_nodes(st, pargs)
	if rc != sqlite_ok {
		return c.sqlite_fail(rc, stmt)
	}
	// the names are the program's that answered the first row (columns)
	mut cols := unsafe { sql_no_cols }
	// one row (a primary-key read) is the rows' one item in its own node
	// array's spare last slot (sqlite_row_node); a second row starts the list
	mut first := unsafe { sql_no_items }
	mut row_nodes := unsafe { sql_no_items }
	mut nrows := 0
	for {
		rc = C.sqlite3_step(st)
		if sqlite_is_error(rc) {
			return c.sqlite_fail(rc, stmt)
		}
		if rc == sqlite_done {
			break
		}
		if nrows == 0 {
			cols = e.columns()
		}
		row, nodes := sqlite_row_node(st, cols)
		if nrows == 0 {
			first = unsafe { nodes[nodes.len - 1..] }
			first[0] = row
		} else {
			if nrows == 1 {
				row_nodes = []cx.Node{cap: 4}
				row_nodes << first[0]
			}
			row_nodes << row
		}
		nrows++
	}
	return cx.mk_element(cx.Element{
		name:  'rows'
		attrs: unsafe { sql_no_attrs }
		items: if nrows == 1 { first } else { row_nodes }
	})
}

// sqlite_row_node builds one answer row, `[row [COL 'text'] …]`, from the
// statement's current row in two allocations besides its elements
// (cx-platform-db#8, cx-examples#301): every column's text is copied into one
// buffer, each NUL-terminated as tos_clone left it, and the row's column
// nodes and each column's one-item list are slices of one node array — where
// a column cost a string, a list and its element, and the row a list of its
// own. The array's last slot is left free for query_nodes (a one-row answer's
// item list). A slice's capacity is its length, so an append to one copies it
// out first and never writes into a neighbour.
fn sqlite_row_node(st &C.sqlite3_stmt, cols []string) (cx.Node, []cx.Node) {
	ncols := cols.len
	// one pass reads each column's text and length once (each call takes the
	// connection's mutex; the second pass read both again, a quarter of the
	// row's cost): a column's text stays valid while no call converts that
	// column again and the statement does not step (sqlite3_column_blob's
	// rule), so the copy below reads the pointers the first pass kept. A row
	// wider than the stack's 16 reads each column twice, as before.
	mut ptrs := [16]usize{}
	mut lens := [16]int{}
	kept := ncols <= 16
	mut total := 0
	for i in 0 .. ncols {
		v := C.sqlite3_column_text(st, i)
		if v != unsafe { nil } {
			n := int(C.sqlite3_column_bytes(st, i))
			total += n + 1
			if kept {
				ptrs[i] = usize(voidptr(v))
				lens[i] = n
			}
		} else if kept {
			ptrs[i] = 0
		}
	}
	mut buf := unsafe { &u8(nil) }
	if total > 0 {
		buf = unsafe { malloc_noscan(total) }
	}
	mut nodes := []cx.Node{len: 2 * ncols + 1}
	mut off := 0
	for i in 0 .. ncols {
		mut text := ''
		v := if kept { unsafe { &u8(voidptr(ptrs[i])) } } else { unsafe { &u8(C.sqlite3_column_text(st, i)) } }
		if v != unsafe { nil } {
			n := if kept { lens[i] } else { int(C.sqlite3_column_bytes(st, i)) }
			unsafe {
				vmemcpy(buf + off, v, n)
				buf[off + n] = 0
				text = tos(buf + off, n)
			}
			off += n + 1
		}
		nodes[ncols + i] = cx.mk_string(text)
		nodes[i] = cx.mk_element(cx.Element{
			name:  cols[i]
			attrs: unsafe { sql_no_attrs }
			items: unsafe { nodes[ncols + i..ncols + i + 1] }
		})
	}
	return cx.mk_element(cx.Element{
		name:  'row'
		attrs: unsafe { sql_no_attrs }
		items: unsafe { nodes[..ncols] }
	}), nodes
}

// exec_node is run() for `[$sql-exec]`, its answer built straight from the
// statement — `[result changes=N last-rowid=R]`, what sql_exec_impl builds
// from run()'s SqlResult — without run()'s column read, rows and SqlResult
// (cx-private#1836). The statement, its binds, the [par] read transaction,
// every refusal, the steps and the reset are run()'s.
// exec_run runs a statement that answers no rows over its parameters and
// answers its changes and last insert rowid, read under the connection's lock
// as the run's own (exec_node's element carries them; sql_exec_attr_fast hands
// one of them alone, https://github.com/cx-home/cx-platform-reference/issues/15).
fn (mut c SqliteConn) exec_run(stmt string, pargs []cx.Node) !(i64, i64) {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn == unsafe { nil } {
		return SqlClosedError{}
	}
	mut e := c.stmt(stmt)!
	st := e.st
	defer {
		C.sqlite3_reset(st)
	}
	c.par_read_tx(e)
	mut rc := bind_nodes(st, pargs)
	if rc != sqlite_ok {
		return c.sqlite_fail(rc, stmt)
	}
	for {
		rc = C.sqlite3_step(st)
		if sqlite_is_error(rc) {
			return c.sqlite_fail(rc, stmt)
		}
		if rc == sqlite_done {
			break
		}
	}
	return i64(C.sqlite3_changes(c.conn)), i64(C.sqlite3_last_insert_rowid(c.conn))
}

fn (mut c SqliteConn) exec_node(stmt string, pargs []cx.Node) !cx.Node {
	changes, rowid := c.exec_run(stmt, pargs)!
	return cx.mk_element(cx.Element{
		name:  'result'
		items: unsafe { sql_no_items }
		attrs: [
			cx.Attribute{
				name:  'changes'
				value: cx.sv_of(changes)
			},
			cx.Attribute{
				name:  'last-rowid'
				value: cx.sv_of(rowid)
			},
		]
	})
}

// sql_exec_attr_fast is sql_exec_fast for a call that reads one attribute of
// the answer (`[$sql-exec …]@changes`, sql_attr_builtin): the attribute alone,
// no [result] element. Its third answer: 1 = the attribute; 2 = a failed run's
// err node; 0 = any other engine, or a handle another thread closed after its
// lookup, nothing having run.
fn sql_exec_attr_fast(mut conn SqlConn, stmt string, pargs []cx.Node, attr string) (cx.Attribute, cx.Node, int) {
	if mut conn is SqliteConn {
		changes, rowid := conn.exec_run(stmt, pargs) or {
			if err is SqlClosedError {
				return cx.Attribute{}, cx.Node{}, 0
			}
			return cx.Attribute{}, sql_run_err(err), 2
		}
		n := if attr == 'changes' { changes } else { rowid }
		return cx.Attribute{
			name:  attr
			value: cx.sv_of(n)
		}, cx.Node{}, 1
	}
	return cx.Attribute{}, cx.Node{}, 0
}

// sql_exec_fast answers sql_exec_impl for a sqlite connection through
// exec_node; (_, false) for any other engine, which keeps run().
fn sql_exec_fast(mut conn SqlConn, stmt string, pargs []cx.Node) (cx.Node, bool) {
	if mut conn is SqliteConn {
		// a handle another thread closed after its lookup: sql_run_p's path
		// answers it as the registry does (unknown sql handle N)
		n := conn.exec_node(stmt, pargs) or {
			if err is SqlClosedError {
				return cx.Node{}, false
			}
			return sql_run_err(err), true
		}
		return n, true
	}
	return cx.Node{}, false
}

// SqlRowError: a `[$sql-exec-many]` row the engine refused (exec_many) — the
// engine's own error and the row's 1-based position.
struct SqlRowError {
	Error
	inner IError
	row   int
}

fn (e SqlRowError) msg() string {
	return e.inner.msg()
}

// exec_many runs `stmt` once a row (db_access.md §7.5, cx-platform-db#18):
// prepared once (the statement cache), the connection's lock held over every
// row, each row bound straight from its nodes (bind_nodes) and stepped to its
// end, then reset for the next. Answers the rows' changes summed (a statement
// that writes nothing adds none, as sqlite3_changes would repeat the last
// write's) and the last insert rowid after the last row; a refused row stops
// the run as an SqlRowError, the rows before it having run.
fn (mut c SqliteConn) exec_many(stmt string, rows [][]cx.Node) !(i64, i64) {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn == unsafe { nil } {
		return SqlClosedError{}
	}
	if rows.len == 0 {
		return i64(0), i64(C.sqlite3_last_insert_rowid(c.conn))
	}
	mut e := c.stmt(stmt)!
	st := e.st
	defer {
		C.sqlite3_reset(st)
	}
	c.par_read_tx(e)
	writes := C.sqlite3_stmt_readonly(st) == 0
	mut changes := i64(0)
	for k, row in rows {
		mut rc := bind_nodes(st, row)
		if rc != sqlite_ok {
			return SqlRowError{
				inner: c.sqlite_fail(rc, stmt)
				row:   k + 1
			}
		}
		for {
			rc = C.sqlite3_step(st)
			if sqlite_is_error(rc) {
				return SqlRowError{
					inner: c.sqlite_fail(rc, stmt)
					row:   k + 1
				}
			}
			if rc == sqlite_done {
				break
			}
		}
		if writes {
			changes += i64(C.sqlite3_changes(c.conn))
		}
		C.sqlite3_reset(st)
	}
	return changes, i64(C.sqlite3_last_insert_rowid(c.conn))
}

// sql_exec_many_fast answers sql_exec_many_impl for a sqlite connection
// through exec_many; (_, false) for any other engine, which runs run() a row,
// or a handle another thread closed after its lookup.
fn sql_exec_many_fast(mut conn SqlConn, stmt string, rows [][]cx.Node) (cx.Node, bool) {
	if mut conn is SqliteConn {
		changes, rowid := conn.exec_many(stmt, rows) or {
			if err is SqlClosedError {
				return cx.Node{}, false
			}
			if err is SqlRowError {
				return sql_row_err(err.inner, err.row), true
			}
			return sql_run_err(err), true
		}
		return sql_many_result(changes, rowid, rows.len), true
	}
	return cx.Node{}, false
}

// bind_named binds one field's §7.1 parameter at placeholder index `i`, as
// bind_nodes binds a positional one.
@[inline]
fn bind_named(st &C.sqlite3_stmt, i int, a cx.Node) int {
	return if a.is_element() {
		C.sqlite3_bind_null(st, i)
	} else if a.scalar_node().value.is_int() {
		C.sqlite3_bind_int64(st, i, a.scalar_node().value.int_value())
	} else {
		s := a.scalar_node().value.string_value()
		C.sqlite3_bind_text(st, i, &char(s.str), s.len, 0)
	}
}

// exec_many_named is exec_many over named rows (db_access.md §7.5, RULED:
// DECIDE-1 (4)): the statement prepared once, its parameter names read from
// it (every one a :name, else a refusal naming its position), every row's
// fields matched to them before any row runs, then each row bound by name and
// stepped under the one lock.
fn (mut c SqliteConn) exec_many_named(stmt string, rows [][]SqlNamedField) !(i64, i64) {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn == unsafe { nil } {
		return SqlClosedError{}
	}
	if rows.len == 0 {
		return i64(0), i64(C.sqlite3_last_insert_rowid(c.conn))
	}
	mut e := c.stmt(stmt)!
	st := e.st
	defer {
		C.sqlite3_reset(st)
	}
	cnt := int(C.sqlite3_bind_parameter_count(st))
	mut names := []string{cap: cnt}
	for i in 1 .. cnt + 1 {
		p := C.sqlite3_bind_parameter_name(st, i)
		if isnil(p) {
			return SqlOperandError{
				text: ': ' + sql_named_positional_msg(i, '?')
			}
		}
		nm := unsafe { cstring_to_vstring(p) }
		if !nm.starts_with(':') {
			return SqlOperandError{
				text: ': ' + sql_named_positional_msg(i, nm)
			}
		}
		names << nm[1..]
	}
	for k, fields in rows {
		sql_named_match(fields, names, k + 1) or {
			return SqlOperandError{
				text: ' ' + err.msg()
			}
		}
	}
	c.par_read_tx(e)
	writes := C.sqlite3_stmt_readonly(st) == 0
	mut changes := i64(0)
	for k, fields in rows {
		for f in fields {
			mut rc := bind_named(st, names.index(f.name) + 1, f.node)
			if rc != sqlite_ok {
				return SqlRowError{
					inner: c.sqlite_fail(rc, stmt)
					row:   k + 1
				}
			}
		}
		for {
			rc := C.sqlite3_step(st)
			if sqlite_is_error(rc) {
				return SqlRowError{
					inner: c.sqlite_fail(rc, stmt)
					row:   k + 1
				}
			}
			if rc == sqlite_done {
				break
			}
		}
		if writes {
			changes += i64(C.sqlite3_changes(c.conn))
		}
		C.sqlite3_reset(st)
	}
	return changes, i64(C.sqlite3_last_insert_rowid(c.conn))
}

// exec_many_shaped is exec_many_named over rows of the first row's shape
// (sql_named_rows_shaped; cx-platform-connector#61 E1): the first row's
// fields matched to the statement's names as exec_many_named matches every
// row (each row names the same fields, so it answers what that would), each
// field's placeholder index computed once, then every row's values bound at
// those indexes straight from the row's nodes — no field list, no name match
// and no index scan a row.
fn (mut c SqliteConn) exec_many_shaped(stmt string, first []SqlNamedField, rows []cx.Node) !(i64, i64) {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn == unsafe { nil } {
		return SqlClosedError{}
	}
	mut e := c.stmt(stmt)!
	st := e.st
	defer {
		C.sqlite3_reset(st)
	}
	cnt := int(C.sqlite3_bind_parameter_count(st))
	mut names := []string{cap: cnt}
	for i in 1 .. cnt + 1 {
		p := C.sqlite3_bind_parameter_name(st, i)
		if isnil(p) {
			return SqlOperandError{
				text: ': ' + sql_named_positional_msg(i, '?')
			}
		}
		nm := unsafe { cstring_to_vstring(p) }
		if !nm.starts_with(':') {
			return SqlOperandError{
				text: ': ' + sql_named_positional_msg(i, nm)
			}
		}
		names << nm[1..]
	}
	sql_named_match(first, names, 1) or {
		return SqlOperandError{
			text: ' ' + err.msg()
		}
	}
	mut pos := []int{len: first.len}
	for j, f in first {
		pos[j] = names.index(f.name) + 1
	}
	c.par_read_tx(e)
	writes := C.sqlite3_stmt_readonly(st) == 0
	mut changes := i64(0)
	for k, r in rows {
		for j in 0 .. pos.len {
			v := sql_named_value_at(r, j)
			mut rc := if v.is_null() {
				C.sqlite3_bind_null(st, pos[j])
			} else {
				bind_named(st, pos[j], v)
			}
			if rc != sqlite_ok {
				return SqlRowError{
					inner: c.sqlite_fail(rc, stmt)
					row:   k + 1
				}
			}
		}
		for {
			rc := C.sqlite3_step(st)
			if sqlite_is_error(rc) {
				return SqlRowError{
					inner: c.sqlite_fail(rc, stmt)
					row:   k + 1
				}
			}
			if rc == sqlite_done {
				break
			}
		}
		if writes {
			changes += i64(C.sqlite3_changes(c.conn))
		}
		C.sqlite3_reset(st)
	}
	return changes, i64(C.sqlite3_last_insert_rowid(c.conn))
}

// sql_exec_many_shaped_fast answers sql_exec_many_named for a sqlite
// connection through exec_many_shaped, as sql_exec_many_named_fast does;
// (_, false) for any other engine or a handle closed after its lookup.
fn sql_exec_many_shaped_fast(mut conn SqlConn, stmt string, first []SqlNamedField, rows []cx.Node) (cx.Node, bool) {
	if mut conn is SqliteConn {
		changes, rowid := conn.exec_many_shaped(stmt, first, rows) or {
			if err is SqlClosedError {
				return cx.Node{}, false
			}
			if err is SqlOperandError {
				return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many${err.msg()}'), true
			}
			if err is SqlRowError {
				return sql_row_err(err.inner, err.row), true
			}
			return sql_run_err(err), true
		}
		return sql_many_result(changes, rowid, rows.len), true
	}
	return cx.Node{}, false
}

// sql_exec_many_named_fast answers sql_exec_many_named for a sqlite
// connection through exec_many_named; (_, false) for any other engine, which
// takes the :name scan, or a handle another thread closed after its lookup.
fn sql_exec_many_named_fast(mut conn SqlConn, stmt string, rows [][]SqlNamedField) (cx.Node, bool) {
	if mut conn is SqliteConn {
		changes, rowid := conn.exec_many_named(stmt, rows) or {
			if err is SqlClosedError {
				return cx.Node{}, false
			}
			if err is SqlOperandError {
				return mk_err('cx-err:CXER0100', 'E_OPERAND_KIND: sql-exec-many${err.msg()}'), true
			}
			if err is SqlRowError {
				return sql_row_err(err.inner, err.row), true
			}
			return sql_run_err(err), true
		}
		return sql_many_result(changes, rowid, rows.len), true
	}
	return cx.Node{}, false
}

// sql_query_fast answers sql_query_impl for a sqlite connection through
// query_nodes; (_, false) for any other engine, which keeps run().
fn sql_query_fast(mut conn SqlConn, stmt string, pargs []cx.Node) (cx.Node, bool) {
	if mut conn is SqliteConn {
		n := conn.query_nodes(stmt, pargs) or {
			if err is SqlClosedError {
				return cx.Node{}, false
			}
			return sql_run_err(err), true
		}
		return n, true
	}
	return cx.Node{}, false
}

fn (mut c SqliteConn) shutdown() {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.conn != unsafe { nil } {
		c.end_implicit_tx()
		c.finalize_all()
		C.sqlite3_close(c.conn)
		c.conn = unsafe { nil }
	}
}

// sql_open_memory_for_test registers an in-memory conn without the cap gate, so
// gated tests can exercise exec/query directly.
fn sql_open_memory_for_test() cx.Node {
	conn := new_sqlite_conn('sqlite://:memory:') or {
		return mk_err('cx-err:CXER1101', 'connect: ${err.msg()}')
	}
	return sql_register(conn, ':memory:')
}

// ── one read transaction per [par] worker share (cx-private#1936, RULED: SQLPAR-1) ──
//
// k `[par]` workers of one process reading one SQLite file serialized inside
// SQLite: every autocommit SELECT opens and closes its own WAL read
// transaction, and each of those takes the file's shm node mutex, shm fcntl
// locks and an fstat — and SQLite keeps ONE shm node per file per process, so
// every worker's connection shares it (#1923: ~33 % of each worker waiting at
// k=2, the k=2 run slower than k=1). So on a `[par]` worker thread a plain read
// (a read-only SELECT / WITH / VALUES) outside any transaction on a WAL file
// opens a deferred read transaction, and the share's later reads reuse it: one
// snapshot per share, one shm lock round per share. It ends (COMMIT) before
// any other statement on the handle — a write, a PRAGMA, an explicit BEGIN or
// SAVEPOINT, which then run exactly as written — at sql-close, and at the end
// of the worker's item, before its result reaches the parent (code.par_item_end).
// Off a `[par]` worker, and on a file in any other journal mode (a rollback
// journal's read lock would hold off other connections' writers), every
// statement stays autocommit. Never an immutable or mode=ro open.

fn C.sqlite3_stmt_readonly(&C.sqlite3_stmt) i32
fn C.sqlite3_get_autocommit(&C.sqlite3) i32
fn C.sqlite3_exec(&C.sqlite3, &char, voidptr, voidptr, &&char) i32

// the connections holding an implicit read transaction, for the item-end hook
__global (
	g_sqlite_held map[voidptr]&SqliteConn
)

const g_sqlite_held_lock = sync.new_mutex()

fn init() {
	// in the link kit the sql pack's composer line installs it
	// (sql_ring2_register; cx-private#2008), so an executable whose program
	// opens no sql database links no sqlite
	$if !cx_kit ? {
		code.on_par_item_end(sqlite_par_item_end)
	}
}

// sqlite_kit_hooks: the hook init() installs outside the link kit.
fn sqlite_kit_hooks() {
	code.on_par_item_end(sqlite_par_item_end)
}

// sqlite_par_item_end ends the calling worker's implicit read transactions.
fn sqlite_par_item_end() {
	tok := code.par_worker_token()
	mut mine := []&SqliteConn{}
	g_sqlite_held_lock.lock()
	for _, c in g_sqlite_held {
		if c.tx_token == tok {
			mine << c
		}
	}
	g_sqlite_held_lock.unlock()
	for mut c in mine {
		// under the connection's lock, and still this worker's: another
		// worker sharing the handle may have ended it since (SqliteConn.mu)
		c.mu.lock()
		if c.tx_token == tok {
			c.end_implicit_tx()
		}
		c.mu.unlock()
	}
}

// sqlite_plain_read_text: the statement's first keyword is SELECT, WITH or
// VALUES (sqlite3_stmt_readonly also answers true for BEGIN, COMMIT, SAVEPOINT,
// most PRAGMAs and EXPLAIN, none of which may run inside the implicit read).
fn sqlite_plain_read_text(stmt string) bool {
	t := stmt.trim_left(' \t\r\n(')
	mut n := 0
	for n < t.len && t[n].is_letter() {
		n++
	}
	kw := t[..n].to_lower()
	return kw == 'select' || kw == 'with' || kw == 'values'
}

fn sqlite_pragma_text(stmt string) bool {
	return stmt.trim_left(' \t\r\n').to_lower().starts_with('pragma')
}

// par_read_tx keeps or ends the implicit read transaction for `e`, and opens
// one for a plain read on a `[par]` worker (the section above).
fn (mut c SqliteConn) par_read_tx(e &SqliteStmt) {
	plain_read := e.plain_read
	if c.implicit_tx {
		if plain_read {
			return
		}
		c.end_implicit_tx()
	}
	if !plain_read {
		if e.pragma {
			c.wal_state = 0
		}
		return
	}
	tok := code.par_worker_token()
	if tok == 0 || C.sqlite3_get_autocommit(c.conn) == 0 || !c.is_wal() {
		return
	}
	if C.sqlite3_exec(c.conn, c'BEGIN', unsafe { nil }, unsafe { nil }, unsafe { nil }) != sqlite_ok {
		return
	}
	c.implicit_tx = true
	c.tx_token = tok
	g_sqlite_held_lock.lock()
	g_sqlite_held[voidptr(c.conn)] = &c
	g_sqlite_held_lock.unlock()
	code.par_worker_note_pending()
}

// end_implicit_tx commits the implicit read transaction, if one is open (a
// read transaction has nothing to write: COMMIT only releases the snapshot).
fn (mut c SqliteConn) end_implicit_tx() {
	if !c.implicit_tx {
		return
	}
	c.implicit_tx = false
	c.tx_token = 0
	g_sqlite_held_lock.lock()
	g_sqlite_held.delete(voidptr(c.conn))
	g_sqlite_held_lock.unlock()
	if C.sqlite3_get_autocommit(c.conn) == 0 {
		if C.sqlite3_exec(c.conn, c'COMMIT', unsafe { nil }, unsafe { nil }, unsafe { nil }) != sqlite_ok {
			C.sqlite3_exec(c.conn, c'ROLLBACK', unsafe { nil }, unsafe { nil }, unsafe { nil })
		}
	}
}

// is_wal answers whether the file is in WAL mode, read once per connection and
// again after any PRAGMA the program runs on it.
fn (mut c SqliteConn) is_wal() bool {
	if c.wal_state == 0 {
		mut st := &C.sqlite3_stmt(unsafe { nil })
		c.wal_state = 2
		if C.sqlite3_prepare_v2(c.conn, c'PRAGMA journal_mode', -1, &st, 0) == sqlite_ok {
			if C.sqlite3_step(st) == sqlite_row {
				v := unsafe { &u8(C.sqlite3_column_text(st, 0)) }
				if v != unsafe { nil } {
					mode := unsafe { tos_clone(v) }
					if mode.to_lower() == 'wal' {
						c.wal_state = 1
					}
				}
			}
			C.sqlite3_finalize(st)
		}
	}
	return c.wal_state == 1
}
