module cxdb

import hash.crc32

// mysql engine for the SQL surface (sql.v) — gated `-d cx_db_mysql`, so the
// default/wasm build never links libmysqlclient. Implements the SqlConn trait.
// URL: mysql://[user[:password]@]host[:port]/dbname ; open cap-guards `net`.
//
// The connection is this file's own `MYSQL*`, driven through libmysqlclient's
// C API directly, as the sqlite engine drives its own `sqlite3*`; its header,
// link and C declarations, and the two C headers below, are
// sql_mysql_link_d_cx_db_mysql.v's (cx-private#2022: a lazy build loads
// libmysqlclient on the first open). The fork's `DB` keeps its connection
// private, and the real-server step (RULED: DBLANE-1) needed two things only
// that handle answers: §6.1's SQLSTATE (`mysql_sqlstate`, RULED: 1494-a), and
// a real parameter binding in place of the old `?` splice, so that db_access.md
// §7.1's absent parameter (RULED: DBNUL-1) binds MYSQL_TYPE_NULL at its
// position and a present one binds as text — a spliced `'5'` is not a number
// where the grammar wants one (`LIMIT ?`, db-236).

fn C.mysql_sqlstate(mysql &C.MYSQL) &char
fn C.mysql_insert_id(mysql &C.MYSQL) u64
fn C.mysql_field_count(mysql &C.MYSQL) u32
fn C.mysql_fetch_lengths(res &C.MYSQL_RES) &u64
fn C.mysql_stmt_sqlstate(stmt &C.MYSQL_STMT) &char
fn C.mysql_stmt_affected_rows(stmt &C.MYSQL_STMT) u64
fn C.mysql_stmt_insert_id(stmt &C.MYSQL_STMT) u64
fn C.mysql_stmt_param_count(stmt &C.MYSQL_STMT) u64
fn C.cxdb_mysql_bind_text(b &C.MYSQL_BIND, s &char, len &u64)
fn C.cxdb_mysql_bind_null(b &C.MYSQL_BIND)
fn C.cxdb_mysql_bind_out(b &C.MYSQL_BIND, buf voidptr, cap u64, len &u64, is_null &bool)

fn C.cxdb_mysql_binlog_read(m &C.MYSQL, file &char, pos u64, server_id u32, max int, o &C.cxdb_binlog_out) int

// mysql_col_cap: the text buffer each result column is first read into.
const mysql_col_cap = 256

struct MysqlConn {
mut:
	conn &C.MYSQL = unsafe { nil }
	// host … password — kept for the binlog read, which dumps on a connection of
	// its own (a COM_BINLOG_DUMP connection serves nothing else until it is closed).
	host     string
	port     u32
	user     string
	password string
}

fn mysql_url_parse(url string) (string, u32, string, string, string) {
	mut s := url
	if s.starts_with('mysql://') {
		s = s['mysql://'.len..]
	}
	mut user := 'root'
	mut password := ''
	if s.contains('@') {
		cred := s.all_before('@')
		s = s.all_after('@')
		if cred.contains(':') {
			user = cred.all_before(':')
			password = cred.all_after(':')
		} else {
			user = cred
		}
	}
	mut dbname := ''
	if s.contains('/') {
		dbname = s.all_after('/')
		s = s.all_before('/')
	}
	mut host := s
	mut port := u32(3306)
	if s.contains(':') {
		host = s.all_before_last(':')
		port = s.all_after_last(':').u32()
	}
	if host == '' {
		host = '127.0.0.1'
	}
	return host, port, user, password, dbname
}

fn my_text(s &char) string {
	if s == unsafe { nil } {
		return ''
	}
	return unsafe { cstring_to_vstring(s) }
}

fn new_mysql_conn(url string) !SqlConn {
	host, port, user, password, dbname := mysql_url_parse(url)
	return mysql_open(host, port, user, password, dbname)
}

// mysql_open connects to a mysql server from its parts (dbname '' = none) — $sql-open's
// mysql:// URL comes here through new_mysql_conn (cx-private#2022; cx-platform-store's
// SQL-server substrate called it directly until the mysql store location went,
// cx-platform-store#144).
pub fn mysql_open(host string, port u32, user string, password string, dbname string) !SqlConn {
	mysql_lib_ready()!
	conn := C.mysql_init(unsafe { nil })
	if conn == unsafe { nil } {
		return error('libmysqlclient could not allocate a connection')
	}
	db := if dbname == '' { unsafe { &char(nil) } } else { &char(dbname.str) }
	if C.mysql_real_connect(conn, &char(host.str), &char(user.str), &char(password.str), db, port,
		unsafe { nil }, u64(0)) == unsafe { nil } {
		msg := my_text(&char(C.mysql_error(conn)))
		C.mysql_close(conn)
		return error(msg)
	}
	return &MysqlConn{
		conn:     conn
		host:     host
		port:     port
		user:     user
		password: password
	}
}

// the failure the server answered, in its own words, with its SQLSTATE as
// §6.1's `sqlstate=` (RULED: 1494-a).
fn (c &MysqlConn) conn_fail() SqlBackendError {
	return SqlBackendError{
		backend: 'mysql'
		state:   my_text(C.mysql_sqlstate(c.conn))
		message: my_text(&char(C.mysql_error(c.conn)))
	}
}

fn stmt_fail(st &C.MYSQL_STMT) SqlBackendError {
	return SqlBackendError{
		backend: 'mysql'
		state:   my_text(C.mysql_stmt_sqlstate(st))
		message: my_text(&char(C.mysql_stmt_error(st)))
	}
}

// run executes one statement. With no parameter it is `mysql_real_query`, as
// the engine always ran it; with parameters it is a prepared statement whose
// `?` holes are bound — each present value as text, an ABSENT one
// (`[param null=true]`, RULED: DBNUL-1) as MYSQL_TYPE_NULL — and whose result
// columns are read back as text. A NULL column reads as '' (db_access.md
// §7.3). `changes` is the affected-row count and `last-rowid` the last insert
// id, as §7.2's mysql row states.
fn (mut c MysqlConn) run(stmt string, params []SqlParam) !SqlResult {
	if stmt.replace('?', '').replace(',', '').trim_space().to_upper() == mysql_binlog_stmt {
		return c.run_binlog(params)
	}
	if stmt.trim_space().to_upper().starts_with(mysql_snapshot_stmt) {
		return c.run_snapshot(stmt.trim_space(), params)
	}
	if params.len == 0 {
		return c.run_plain(stmt)
	}
	return c.run_bound(stmt, params)
}

fn (mut c MysqlConn) run_plain(stmt string) !SqlResult {
	if C.mysql_real_query(c.conn, stmt.str, u32(stmt.len)) != 0 {
		return c.conn_fail()
	}
	mut cols := []string{}
	mut data := [][]string{}
	res := C.mysql_store_result(c.conn)
	if res == unsafe { nil } {
		// No result set: a statement that returns none (DDL, INSERT, UPDATE), or
		// a failure reading one — the field count tells them apart.
		if C.mysql_field_count(c.conn) != 0 {
			return c.conn_fail()
		}
	} else {
		ncols := C.mysql_num_fields(res)
		fields := C.mysql_fetch_fields(res)
		for i in 0 .. ncols {
			cols << unsafe { my_text(&char(fields[i].name)) }
		}
		for {
			row := C.mysql_fetch_row(res)
			if row == unsafe { nil } {
				break
			}
			lens := C.mysql_fetch_lengths(res)
			mut vals := []string{cap: ncols}
			for i in 0 .. ncols {
				v := unsafe { row[i] }
				vals << if v == unsafe { nil } {
					''
				} else {
					unsafe { tos(&u8(v), int(lens[i])) }.clone()
				}
			}
			data << vals
		}
		C.mysql_free_result(res)
	}
	return SqlResult{
		cols:       cols
		rows:       data
		changes:    int(C.mysql_affected_rows(c.conn))
		last_rowid: i64(C.mysql_insert_id(c.conn))
	}
}

fn (mut c MysqlConn) run_bound(stmt string, params []SqlParam) !SqlResult {
	st := C.mysql_stmt_init(c.conn)
	if st == unsafe { nil } {
		return c.conn_fail()
	}
	defer {
		C.mysql_stmt_close(st)
	}
	if C.mysql_stmt_prepare(st, charptr(stmt.str), u32(stmt.len)) != 0 {
		return stmt_fail(st)
	}
	// The server reads one bind per placeholder: a statement with more holes than
	// parameters would have it read past the array, so it is refused here, by the
	// layer (no backend answered, so no state code). Parameters past the last
	// hole are the server's to ignore, as §7.1 leaves them engine-defined.
	holes := int(C.mysql_stmt_param_count(st))
	if holes > params.len {
		return error('the statement has ${holes} `?` placeholders and ${params.len} bind parameter(s) — each placeholder takes one')
	}
	mut in_lens := []u64{len: params.len}
	mut binds := []C.MYSQL_BIND{len: params.len}
	for i, p in params {
		in_lens[i] = u64(p.value.len)
		if p.null {
			unsafe { C.cxdb_mysql_bind_null(&binds[i]) }
		} else {
			unsafe { C.cxdb_mysql_bind_text(&binds[i], &char(p.value.str), &in_lens[i]) }
		}
	}
	if C.mysql_stmt_bind_param(st, unsafe { &C.MYSQL_BIND(binds.data) }) {
		return stmt_fail(st)
	}
	if C.mysql_stmt_execute(st) != 0 {
		return stmt_fail(st)
	}
	mut cols := []string{}
	mut data := [][]string{}
	mut changes := int(C.mysql_stmt_affected_rows(st))
	last_rowid := i64(C.mysql_stmt_insert_id(st))
	meta := C.mysql_stmt_result_metadata(st)
	if meta != unsafe { nil } {
		defer {
			C.mysql_free_result(meta)
		}
		ncols := C.mysql_num_fields(meta)
		fields := C.mysql_fetch_fields(meta)
		for i in 0 .. ncols {
			cols << unsafe { my_text(&char(fields[i].name)) }
		}
		// Bind every column as text into a buffer of its own: a value that fits is
		// read from it, a longer one — the fetch reports its full length — is read
		// again whole with fetch_column. A zero-capacity buffer is not enough:
		// the server converts a numeric column to text only into a buffer (db-212
		// read an empty string for `? + ?` that way).
		mut lens := []u64{len: ncols}
		mut nulls := []bool{len: ncols}
		mut bufs := [][]u8{cap: ncols}
		mut out := []C.MYSQL_BIND{len: int(ncols)}
		for i in 0 .. ncols {
			bufs << []u8{len: mysql_col_cap}
			unsafe {
				C.cxdb_mysql_bind_out(&out[i], bufs[i].data, u64(mysql_col_cap), &lens[i],
					&nulls[i])
			}
		}
		if C.mysql_stmt_bind_result(st, unsafe { &C.MYSQL_BIND(out.data) }) {
			return stmt_fail(st)
		}
		if C.mysql_stmt_store_result(st) != 0 {
			return stmt_fail(st)
		}
		changes = int(C.mysql_stmt_affected_rows(st))
		for {
			rc := C.mysql_stmt_fetch(st)
			if rc == C.MYSQL_NO_DATA {
				break
			}
			if rc != 0 && rc != C.MYSQL_DATA_TRUNCATED {
				return stmt_fail(st)
			}
			mut vals := []string{cap: ncols}
			for i in 0 .. ncols {
				if nulls[i] || lens[i] == 0 {
					vals << ''
					continue
				}
				n := int(lens[i])
				if n <= mysql_col_cap {
					vals << bufs[i][..n].bytestr()
					continue
				}
				mut buf := []u8{len: n + 1}
				mut got := u64(0)
				mut isnull := false
				mut col := C.MYSQL_BIND{}
				C.cxdb_mysql_bind_out(&col, buf.data, u64(n + 1), &got, &isnull)
				if C.mysql_stmt_fetch_column(st, &col, u32(i), 0) != 0 {
					return stmt_fail(st)
				}
				vals << buf[..n].bytestr()
			}
			data << vals
		}
		C.mysql_stmt_free_result(st)
	}
	return SqlResult{
		cols:       cols
		rows:       data
		changes:    changes
		last_rowid: last_rowid
	}
}

// ── the binlog read (cx-platform-connector#27; RULED: STREAM-1) ─────────────────
//
// `CX BINLOG` (its three `?` holes optional: `CX BINLOG ?, ?, ?` is the same
// statement) with three parameters — the binlog file ('' = the server's first),
// the position to read from, and the most events to answer — is the one statement
// this engine answers itself rather than sending: the binary log is read through
// the replication protocol, not SQL, and sync.md §3.4's log read goes through the
// same envelope and audit record as every other statement. It answers one row per
// event: n, file (the binlog the event is in, followed across ROTATE), pos (where
// it starts), next (where the next one starts), type (the v4 event type code) and
// data (the event's bytes past the 19-byte header, hex). The reading user needs
// REPLICATION SLAVE; the engine reports the server's refusal as it is.
const mysql_binlog_stmt = 'CX BINLOG'

fn mysql_u32le(b []u8, at int) u64 {
	return u64(b[at]) | (u64(b[at + 1]) << 8) | (u64(b[at + 2]) << 16) | (u64(b[at + 3]) << 24)
}

fn (mut c MysqlConn) run_binlog(params []SqlParam) !SqlResult {
	if params.len != 3 {
		return error('`CX BINLOG` takes three parameters — the binlog file, the position, the most events — and was given ${params.len}')
	}
	file := params[0].value
	pos := params[1].value.u64()
	max := params[2].value.int()
	if max < 1 {
		return error('`CX BINLOG`: the most events must be at least 1, got `${params[2].value}`')
	}
	host, port, user, password := c.host, c.port, c.user, c.password
	r := C.mysql_init(unsafe { nil })
	if r == unsafe { nil } {
		return error('libmysqlclient could not allocate the binlog connection')
	}
	defer {
		C.mysql_close(r)
	}
	if C.mysql_real_connect(r, &char(host.str), &char(user.str), &char(password.str),
		unsafe { &char(nil) }, port, unsafe { nil }, u64(0)) == unsafe { nil } {
		return SqlBackendError{
			backend: 'mysql'
			state:   my_text(C.mysql_sqlstate(r))
			message: my_text(&char(C.mysql_error(r)))
		}
	}
	mut o := C.cxdb_binlog_out{
		buf: unsafe { nil }
	}
	// a server id no real replica holds: the dump is non-blocking and ends with
	// the read, so it never stands beside one for long.
	sid := u32(0x43580000) | (u32(C.getpid()) & 0xffff)
	rc := C.cxdb_mysql_binlog_read(r, &char(file.str), pos, sid, max, &o)
	defer {
		if o.buf != unsafe { nil } {
			unsafe { C.free(o.buf) }
		}
	}
	if rc != 0 {
		return SqlBackendError{
			backend: 'mysql'
			state:   my_text(C.mysql_sqlstate(r))
			message: unsafe { cstring_to_vstring(&char(&o.err[0])) }
		}
	}
	raw := unsafe { o.buf.vbytes(int(o.len)) }
	mut rows := [][]string{}
	mut cur := file
	mut at := 0
	for at + 4 <= raw.len {
		n := int(mysql_u32le(raw, at))
		ev := raw[at + 4..at + 4 + n]
		at += 4 + n
		if ev.len < 19 {
			continue
		}
		typ := int(ev[4])
		size := mysql_u32le(ev, 9)
		next := mysql_u32le(ev, 13)
		body := ev[19..]
		if typ == 4 && body.len >= 8 {
			// ROTATE: the log continues in the named file — and the artificial
			// one the server sends first (next = 0) names the file being read.
			// A checksummed log puts a CRC32 footer after the name, the
			// artificial ROTATE included: the footer is the CRC of the rest of
			// the event, so it is read past only where it is one.
			name_end := if body.len >= 12
				&& crc32.sum(ev[..ev.len - 4]) == u32(mysql_u32le(ev, ev.len - 4)) {
				body.len - 4
			} else {
				body.len
			}
			cur = body[8..name_end].bytestr()
		}
		start := if next >= size { next - size } else { u64(0) }
		rows << [(rows.len + 1).str(), cur, start.str(), next.str(),
			typ.str(), body.hex()]
	}
	return SqlResult{
		cols: ['n', 'file', 'pos', 'next', 'type', 'data']
		rows: rows
	}
}

fn C.getpid() int

// ── the baseline's position (cx-platform-connector#27; sync.md §3.4.3) ─────────
//
// `CX SNAPSHOT <table> FOR <select>` reads <select> with <table> held READ-locked
// and the binary log position the read stands at in two session variables:
//
//   LOCK TABLES <table> READ          waits for every open write of the table to
//                                     end — a write's binlog event is written at
//                                     its commit, before its lock is released —
//                                     and admits none until UNLOCK
//   SHOW BINARY LOG STATUS            the position past every change the read sees
//   SET time_zone = '+00:00'          a TIMESTAMP reads as the UTC text the log's
//                                     decode gives it
//   SET @cx_binlog_file = …, @cx_binlog_pos = …
//   <select>                          may name the two variables
//   UNLOCK TABLES                     always, the read failed or not
//
// so the rows and the position meet exactly: no change of the table lies at or
// before the position and outside the rows, and none after it inside them. This
// is the one place a mysql log reader needs the four statements on ONE
// connection, which the connector's one-statement calls cannot give it; mysql's
// own Binlog_snapshot_* variables are MariaDB's and Percona's, not Oracle's. The
// reading user needs LOCK TABLES on the table and REPLICATION CLIENT. A table
// the select names by an alias must be locked by that alias (mysql's rule).
const mysql_snapshot_stmt = 'CX SNAPSHOT '

fn (mut c MysqlConn) run_snapshot(stmt string, params []SqlParam) !SqlResult {
	rest := stmt[mysql_snapshot_stmt.len..]
	at := rest.to_upper().index(' FOR ') or {
		return error('`CX SNAPSHOT <table> FOR <select>` — no FOR in `${stmt}`')
	}
	table := rest[..at].trim_space()
	sel := rest[at + 5..].trim_space()
	if table == '' || sel == '' {
		return error('`CX SNAPSHOT <table> FOR <select>` names no table or no select in `${stmt}`')
	}
	c.run_plain('LOCK TABLES ${table} READ')!
	defer {
		c.run_plain('UNLOCK TABLES') or {}
	}
	st := c.run_plain('SHOW BINARY LOG STATUS')!
	if st.rows.len == 0 || st.rows[0].len < 2 {
		return error('the server keeps no binary log (SHOW BINARY LOG STATUS answered no row): log_bin is OFF')
	}
	// the read's TIMESTAMPs as UTC text, the text the log's decode gives them
	c.run_plain("SET time_zone = '+00:00'")!
	c.run_bound('SET @cx_binlog_file = ?, @cx_binlog_pos = ?', [
		SqlParam{
			value: st.rows[0][0]
		},
		SqlParam{
			value: st.rows[0][1]
		},
	])!
	return if params.len == 0 { c.run_plain(sel)! } else { c.run_bound(sel, params)! }
}

fn (mut c MysqlConn) shutdown() {
	if c.conn != unsafe { nil } {
		C.mysql_close(c.conn)
		c.conn = unsafe { nil }
	}
}
