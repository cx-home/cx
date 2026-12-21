module cxdb

// postgres engine for the SQL surface (sql.v) — gated `-d cx_db_pg`, so the
// default/wasm build never links libpq. Implements the SqlConn trait. The
// sql-open URL is a libpq conninfo / `postgres://` URI (libpq parses both);
// networked, so sql-open cap-guards `net`.
//
// The connection is this file's own `PGconn*`, driven through libpq's C API
// directly, as the sqlite engine drives its own `sqlite3*`; its header, link
// and C declarations are sql_pg_link_d_cx_db_pg.v's (cx-private#2022: a lazy
// build loads libpq on the first open). The fork's `DB` does not serve here, for three reasons
// the real-server step made concrete (RULED: DBLANE-1): its parameterised
// entry point builds `paramValues` itself from a `[]string`, so db_access.md
// §7.1's absent parameter (RULED: DBNUL-1) had no NULL to bind; its error
// value is a message string with the result already cleared, so §6.1's
// SQLSTATE (RULED: 1494-a) was unreachable; and its connect failure read an
// uninitialised buffer (db-114 answered bytes that were not libpq's words).
// All three are one line each against the handle this file holds.

// PG_DIAG_SQLSTATE ('C') and PG_DIAG_MESSAGE_PRIMARY ('M') — libpq's field
// codes, spelled as the header spells them.
fn C.PQresultErrorField(res &C.PGresult, fieldcode int) &char

struct PgConn {
mut:
	conn &C.PGconn = unsafe { nil }
}

// pg_text: a libpq C string as V text, '' for NULL, trailing newline gone
// (libpq ends every message with one).
fn pg_text(s &char) string {
	if s == unsafe { nil } {
		return ''
	}
	return unsafe { cstring_to_vstring(s) }.trim_right('\n')
}

// pg_open connects to a postgres server from a libpq conninfo or postgres:// URI (cx-private#2022:
// written for cx-platform-store's SQL-server substrate, which went with the postgres store
// location, cx-platform-store#144; the entry stays public).
pub fn pg_open(conninfo string) !SqlConn {
	return new_pg_conn(conninfo)
}

fn new_pg_conn(url string) !SqlConn {
	pq_lib_ready()!
	conn := C.PQconnectdb(&char(url.str))
	if conn == unsafe { nil } {
		return error('libpq could not allocate a connection')
	}
	if C.PQstatus(conn) != C.CONNECTION_OK {
		msg := pg_text(C.PQerrorMessage(conn))
		C.PQfinish(conn)
		return error(msg)
	}
	return &PgConn{
		conn: conn
	}
}

// pg_fail is a failure the server answered: its primary message, in its own
// words, and its SQLSTATE as §6.1's `sqlstate=` (RULED: 1494-a). A result
// libpq could not even build (a lost connection) has no fields, so the
// connection's message stands in and the state is absent.
fn (c &PgConn) pg_fail(res &C.PGresult) SqlBackendError {
	if res == unsafe { nil } {
		return SqlBackendError{
			backend: 'postgres'
			message: pg_text(C.PQerrorMessage(c.conn))
		}
	}
	primary := pg_text(C.PQresultErrorField(res, int(`M`)))
	return SqlBackendError{
		backend: 'postgres'
		state:   pg_text(C.PQresultErrorField(res, int(`C`)))
		message: if primary != '' { primary } else { pg_text(C.PQerrorMessage(c.conn)) }
	}
}

// run executes one statement. With no parameter it is `PQexec`, as it always
// was; with parameters it is `PQexecParams` over `$1 … $N` (§7.1's table),
// each value text, and an ABSENT one (`[param null=true]`, RULED: DBNUL-1) a
// NULL entry of paramValues — libpq's own spelling of SQL NULL at that
// position. A NULL column reads as '' (db_access.md §7.3). `changes` is the
// returned row count and `last-rowid` 0, as §7.2's postgres row states.
fn (mut c PgConn) run(stmt string, params []SqlParam) !SqlResult {
	res := if params.len == 0 {
		C.PQexec(c.conn, &char(stmt.str))
	} else {
		mut vals := []&char{len: params.len, init: unsafe { nil }}
		for i, p in params {
			if !p.null {
				vals[i] = &char(p.value.str)
			}
		}
		C.PQexecParams(c.conn, &char(stmt.str), params.len, unsafe { nil }, unsafe { &char(vals.data) },
			unsafe { nil }, unsafe { nil }, 0)
	}
	if res == unsafe { nil } {
		return c.pg_fail(res)
	}
	st := C.PQresultStatus(res)
	if st != C.PGRES_COMMAND_OK && st != C.PGRES_TUPLES_OK {
		e := c.pg_fail(res)
		C.PQclear(res)
		return e
	}
	ncols := int(C.PQnfields(res))
	nrows := int(C.PQntuples(res))
	mut cols := []string{cap: ncols}
	for i in 0 .. ncols {
		cols << pg_text(C.PQfname(res, i))
	}
	mut data := [][]string{cap: nrows}
	for r in 0 .. nrows {
		mut row := []string{cap: ncols}
		for i in 0 .. ncols {
			row << if C.PQgetisnull(res, r, i) != 0 {
				''
			} else {
				unsafe { cstring_to_vstring(C.PQgetvalue(res, r, i)) }
			}
		}
		data << row
	}
	C.PQclear(res)
	return SqlResult{
		cols:       cols
		rows:       data
		changes:    nrows
		last_rowid: 0
	}
}

fn (mut c PgConn) shutdown() {
	if c.conn != unsafe { nil } {
		C.PQfinish(c.conn)
		c.conn = unsafe { nil }
	}
}

// sql_conn_is_pg: the connection is postgres's — db_access.md §7.5's :name
// scan rewrites to $k for it, to ? for every other engine.
fn sql_conn_is_pg(conn SqlConn) bool {
	return conn is PgConn
}
