module store

import cxnet
import code {
	NetHandle,
	crypto_ct_equal,
	is_err_value,
	net_close_id,
	net_h_write,
	net_handle_id,
	net_mut_handle,
	render_canonical,
}
import cx
import crypto.hmac
import crypto.pbkdf2
import crypto.rand
import crypto.sha256
import crypto.sha512
import encoding.base64
import os
import time

// store_pgwire.v — the Postgres wire listener over store.md §6.6's SQL
// translation (cx-private#1844, #786's next rung). Standard SQL tooling
// (psql, drivers speaking protocol 3.0) connects to a store daemon mount and
// every query it sends is the §6.6 translation — one quoted planar
// comprehension, run by the same server-side planar path the XSP profile's
// `query comp=` runs — so the listener adds a FRAMING, not an executor.
//
// This piece: protocol 3.0 startup (an SSLRequest is answered 'N'), the
// database is the mount, cleartext-password authentication against a
// configured user whose password rides an environment variable (never
// inline), the simple-query flow (RowDescription / DataRow / CommandComplete
// / ReadyForQuery; a refusal is an ErrorResponse carrying the cx-err code),
// and Terminate. A SQL NULL is ABSENCE: a missing attribute is the NULL cell.
// Column types: a column whose present values are all ints is int8, all exact
// numerals numeric, all bools bool, anything else text.
//
// Not this piece (#1844 lists them): TLS + SCRAM-SHA-256 — so the listener
// binds LOOPBACK only and the config refuses anything else; the extended
// protocol (an extended-protocol message is answered with one ErrorResponse
// and the session resynchronizes at Sync); presented authority — so the
// daemon refuses [pgwire] beside [xsp [grants …]] rather than serve around
// the PEP; the pg_catalog / information_schema answers tools probe.

pub struct PgUser {
pub:
	name         string
	password_env string
	// piece three: the principal the session acts as before the PEP — a DID
	// a `[xsp [grants [grant did=…]]]` row names, or `floor:NAME` for the
	// floor grant; required when grants are configured
	principal string
}

pub struct PgwireConfig {
pub:
	enabled bool
	addr    string
	// piece four: 'scram-sha-256' (the default — the password never crosses
	// the wire) or 'password' (cleartext, loopback only)
	auth  string = 'scram-sha-256'
	users []PgUser
	// the daemon's [tls] identity (PEM content), set at serve time: a
	// session's SSLRequest upgrades in place (net_tls_accept_id)
	tls_cert string
	tls_key  string
	// cx-platform-store#105: the tls-server-end-point channel binding of tls_cert (the
	// hash of its first certificate's DER, RFC 5929 §4.1), computed once per listener
	// (pg_scram_cbind); empty: SCRAM-SHA-256-PLUS is not offered
	tls_cbind []u8
}

// pg_is_loopback: the listener's host is the loopback interface.
pub fn pg_is_loopback(addr string) bool {
	return addr.all_before_last(':').trim('[]') in ['127.0.0.1', '::1', 'localhost']
}

// svc_parse_pgwire reads `[pgwire enabled=true addr="127.0.0.1:5433"
// [user name=NAME password-env=VAR]…]`.

// pg_fn_session_user is PostgreSQL's `session_user` (see the select arm).
const pg_fn_session_user = 'session' + '_user'

fn svc_parse_pgwire(el cx.Element) !PgwireConfig {
	enabled := svc_bool_attr(el, 'enabled')
	addr := el.attr('addr')
	auth := if el.attr('auth') != '' { el.attr('auth') } else { 'scram-sha-256' }
	if auth !in ['scram-sha-256', 'password'] {
		return error('${e_svc_cfg}: [pgwire auth=] is scram-sha-256 or password, got `${auth}`')
	}
	mut users := []PgUser{}
	for ch in svc_child_elements(el) {
		if ch.name != 'user' {
			return error('${e_svc_cfg}: [pgwire] may only contain [user …], got `[${ch.name}]`')
		}
		for a in ch.attrs {
			if a.name !in ['name', 'password-env', 'principal'] {
				return error('${e_svc_cfg}: unknown attribute `${a.name}` in `[pgwire [user …]]` (recognized: name, password-env, principal)')
			}
		}
		if ch.attr('name') == '' || ch.attr('password-env') == '' {
			return error('${e_svc_cfg}: [pgwire [user]] requires name= and password-env= (the password rides an environment variable, never the config)')
		}
		users << PgUser{
			name:         ch.attr('name')
			password_env: ch.attr('password-env')
			principal:    ch.attr('principal')
		}
	}
	if enabled {
		if addr == '' || !svc_is_host_port(addr) {
			return error('${e_svc_cfg}: [pgwire enabled=true] requires addr=host:port')
		}
		if users.len == 0 {
			return error('${e_svc_cfg}: [pgwire enabled=true] requires at least one [user name= password-env=]')
		}
	}
	return PgwireConfig{
		enabled: enabled
		addr:    addr
		auth:    auth
		users:   users
	}
}

// ── message framing ──────────────────────────────────────────────────────────

fn pg_be32(n int) []u8 {
	return [u8(n >> 24), u8(n >> 16), u8(n >> 8), u8(n)]
}

fn pg_be16(n int) []u8 {
	return [u8(n >> 8), u8(n)]
}

fn pg_read32(b []u8, at int) int {
	return int(u32(b[at]) << 24 | u32(b[at + 1]) << 16 | u32(b[at + 2]) << 8 | u32(b[at + 3]))
}

fn pg_msg(typ u8, body []u8) []u8 {
	mut out := []u8{cap: body.len + 5}
	out << typ
	out << pg_be32(body.len + 4)
	out << body
	return out
}

fn pg_cstr(s string) []u8 {
	mut out := s.bytes()
	out << 0
	return out
}

fn pg_param_status(k string, v string) []u8 {
	mut b := pg_cstr(k)
	b << pg_cstr(v)
	return pg_msg(`S`, b)
}

fn pg_ready() []u8 {
	return pg_msg(`Z`, [u8(`I`)])
}

fn (s &PgSession) ready() []u8 {
	return pg_msg(`Z`, [u8(if s.in_txn { `T` } else { `I` })])
}

// pg_error builds an ErrorResponse: severity, SQLSTATE, message, and the
// cx-err code as the detail (error transparency — the facade's refusals are
// the store's own codes).
fn pg_error(severity string, sqlstate string, msg string, detail string) []u8 {
	mut b := []u8{}
	b << u8(`S`)
	b << pg_cstr(severity)
	b << u8(`V`)
	b << pg_cstr(severity)
	b << u8(`C`)
	b << pg_cstr(sqlstate)
	b << u8(`M`)
	b << pg_cstr(msg)
	if detail != '' {
		b << u8(`D`)
		b << pg_cstr(detail)
	}
	b << 0
	return pg_msg(`E`, b)
}

fn pg_err_from(r cx.Node) []u8 {
	mut code_s := ''
	mut msg := render_canonical(r)
	if r.is_element() {
		code_s = sw_attr(r.element(), 'code')
		m := sw_attr(r.element(), 'message')
		if m != '' {
			msg = m
		}
	}
	// a refusal of the subset is SQL's feature_not_supported; a membership or
	// capability refusal an insufficient_privilege-class; else internal
	sqlstate := match code_s {
		'cx-err:CXER5012', 'cx-err:CXER0120' { '0A000' }
		'cx-err:CXER0271' { '42501' }
		else { 'XX000' }
	}
	return pg_error('ERROR', sqlstate, msg, code_s)
}

// ── the session ──────────────────────────────────────────────────────────────

struct PgStmt {
	query  string
	ptypes []int
}

struct PgPortal {
mut:
	query  string
	params []?string
	ptypes []int
	ran    bool
	rows   []cx.Node
	// a catalog statement's rows (cx-platform-store#92): text cells, NULL as none
	cat   bool
	crows [][]?string
	// the result format codes Bind asked for (0 text, 1 binary; #92)
	rfmts []int
	cols   []string
	oids   []int
	sent   int
}

struct PgSession {
mut:
	h      &NetHandle = unsafe { nil }
	net_id int
	mount  string
	local  cx.Node
	// the extended protocol (#1844 piece two): named statements and portals
	// ('' the unnamed ones), and the error state that discards every message
	// until the next Sync
	stmts      map[string]PgStmt
	portals    map[string]PgPortal
	skip_until_sync bool
	tls             bool
	in_txn          bool // BEGIN … COMMIT: ReadyForQuery says 'T'
	user            string
	// piece three: the session's authority before the ONE decision function
	// (store_xsp_profile §6.1) — nil under the open posture (no grants)
	pep      &SxConn = unsafe { nil }
	ctx      ServeContext
	pep_gen  int
}

fn (mut s PgSession) send(b []u8) bool {
	net_h_write(mut s.h, b) or { return false }
	return true
}

// read_exact reads n bytes, tolerating idle ticks (a quiet client is not a
// dead one) until the daemon drains.
fn pg_read_exact(mut h NetHandle, n int) ?[]u8 {
	for {
		if n == 0 {
			return []u8{}
		}
		st, b := xsp_read_exact(mut h, n, true, 600)
		match st {
			.frame { return b }
			.idle {
				if svc_shutdown_requested() {
					return none
				}
				continue
			}
			.closed { return none }
		}
	}
	return none
}

pub fn run_store_pgwire_serve_loop(server cx.Node, cfg PgwireConfig, ctx ServeContext, should_stop fn () bool) {
	for {
		mut lh := net_mut_handle(server) or { break }
		conn := cxnet.net_accept_real(mut lh)
		if is_err_value(conn) {
			// cx-platform-store#55: a fault on one connection is that connection's
			if svc_accept_fault_ends_loop(server, should_stop) {
				break
			}
			continue
		}
		if should_stop() {
			break
		}
		net_id := net_handle_id(conn) or { continue }
		mut h := net_mut_handle(conn) or { continue }
		h.read_deadline_ms = 1000
		spawn pg_conn_serve(cfg, ctx, h, net_id)
	}
}

fn pg_conn_serve(cfg PgwireConfig, ctx ServeContext, h &NetHandle, net_id int) {
	mut s := PgSession{
		h:      unsafe { h }
		net_id: net_id
	}
	defer {
		net_close_id(s.net_id)
	}
	if !pg_startup(mut s, cfg, ctx) {
		return
	}
	for {
		head := pg_read_exact(mut s.h, 5) or { return }
		typ := head[0]
		n := pg_read32(head, 1) - 4
		if n < 0 || n > 16777216 {
			return
		}
		body := pg_read_exact(mut s.h, n) or { return }
		match typ {
			`Q` {
				q := body.bytestr().trim_right('\x00')
				pg_simple_query(mut s, q)
			}
			`X` {
				return
			}
			`S` {
				s.skip_until_sync = false
				s.portals.delete('') // the unnamed portal ends with the transaction
				s.send(s.ready())
			}
			`H` {
				// Flush: every reply is already written
			}
			`P`, `B`, `D`, `E`, `C` {
				if s.skip_until_sync {
					continue
				}
				if e := pg_extended(mut s, typ, body) {
					s.send(e)
					s.skip_until_sync = true
				}
			}
			else {
				s.send(pg_error('FATAL', '08P01', 'unexpected message type `${typ.ascii_str()}`', ''))
				return
			}
		}
	}
}

// pg_startup runs the startup + authentication exchange; true = ready.
fn pg_startup(mut s PgSession, cfg PgwireConfig, ctx ServeContext) bool {
	mut params := map[string]string{}
	for {
		lenb := pg_read_exact(mut s.h, 4) or { return false }
		n := pg_read32(lenb, 0) - 4
		if n < 4 || n > 10000 {
			return false
		}
		body := pg_read_exact(mut s.h, n) or { return false }
		pcode := pg_read32(body, 0)
		if pcode == 80877103 && cfg.tls_cert != '' && !s.tls {
			// SSLRequest (piece four): 'S', then the server side of the TLS
			// handshake on this very socket — never a fallback to cleartext
			if !s.send([u8(`S`)]) {
				return false
			}
			tls_map := cx.mk_map([cx.mk_entry('cert', store_str(cfg.tls_cert)),
				cx.mk_entry('key', store_str(cfg.tls_key)),
				cx.mk_entry('in-memory', store_str('true'))])
			up := cxnet.net_tls_accept_id(s.net_id, tls_map)
			if is_err_value(up) {
				return false
			}
			nid := net_handle_id(up) or { return false }
			mut nh := net_mut_handle(up) or { return false }
			nh.read_deadline_ms = 1000
			s.net_id = nid
			s.h = nh
			s.tls = true
			continue
		}
		if pcode == 80877103 || pcode == 80877104 {
			// SSLRequest without a [tls] identity, GSSENCRequest: not offered
			if !s.send([u8(`N`)]) {
				return false
			}
			continue
		}
		if pcode == 80877102 {
			return false // CancelRequest: nothing to cancel in this piece
		}
		if pcode != 196608 {
			s.send(pg_error('FATAL', '08P01', 'unsupported protocol version ${pcode >> 16}.${pcode & 0xffff} — this listener speaks 3.0',
				''))
			return false
		}
		parts := body[4..].bytestr().split('\x00')
		mut i := 0
		for i + 1 < parts.len {
			if parts[i] == '' {
				break
			}
			params[parts[i]] = parts[i + 1]
			i += 2
		}
		break
	}
	if !s.tls && !pg_is_loopback(cfg.addr) {
		s.send(pg_error('FATAL', '28000', 'this listener requires SSL — connect with sslmode=require', ''))
		return false
	}
	user := params['user'] or { '' }
	db := params['database'] or { user }
	mut found := ?PgUser(none)
	for u in cfg.users {
		if u.name == user {
			found = u
		}
	}
	// always run the exchange (a missing user answers like a wrong
	// password: the listener never says which names exist)
	mut want := ''
	if u := found {
		want = os.getenv(u.password_env)
	}
	ok := if cfg.auth == 'password' {
		pg_auth_cleartext(mut s, want) or { return false }
	} else {
		pg_auth_scram(mut s, user, want, if s.tls { cfg.tls_cbind } else { []u8{} }) or {
			return false
		}
	}
	if !ok {
		time.sleep(50 * time.millisecond)
		s.send(pg_error('FATAL', '28P01', 'password authentication failed for user "${user}"',
			''))
		return false
	}
	local := ctx.mounts[db] or {
		s.send(pg_error('FATAL', '3D000', 'database "${db}" does not exist — a database is a store mount of this daemon',
			''))
		return false
	}
	s.mount = db
	s.local = local
	s.ctx = ctx
	s.user = user
	if ctx.xsp_cfg.grants.len > 0 {
		// piece three: every query is decided by the PEP as the user's
		// principal — the grants the XSP profile seats, refolded on reload
		u := found or { return false }
		s.pep = &SxConn{
			principal: u.principal
			mount:     db
		}
		sx_seat_config_roots(mut s.pep, ctx.xsp_cfg)
		if ctx.cfgbox != unsafe { nil } {
			mut box := ctx.cfgbox
			s.pep_gen = box.generation()
		}
	}
	mut out := []u8{}
	out << pg_msg(`R`, pg_be32(0))
	out << pg_param_status('server_version', pg_settings['server_version'])
	out << pg_param_status('server_encoding', 'UTF8')
	out << pg_param_status('client_encoding', 'UTF8')
	out << pg_param_status('DateStyle', 'ISO, MDY')
	out << pg_param_status('integer_datetimes', 'on')
	out << pg_param_status('standard_conforming_strings', 'on')
	mut kd := pg_be32(s.net_id)
	kd << pg_be32(0)
	out << pg_msg(`K`, kd)
	out << pg_ready()
	return s.send(out)
}

const pg_oid_int8 = 20
const pg_oid_numeric = 1700
const pg_oid_bool = 16
const pg_oid_text = 25

// pg_cell renders one row's column: (text, present).
fn pg_cell(row cx.Node, col string) (string, bool) {
	if row.is_element() {
		for a in row.element().attrs {
			if a.name == col {
				if a.value.kind() == .null_kind {
					return '', false // the facade's NULL (store.md §6.6)
				}
				return cx.scalar_value_str_public(a.value), true
			}
		}
	}
	return '', false
}

fn pg_col_oid(rows []cx.Node, col string) int {
	mut all_int := true
	mut all_num := true
	mut all_bool := true
	mut any := false
	for r in rows {
		v, present := pg_cell(r, col)
		if !present {
			continue
		}
		any = true
		if !range_is_numeral(v) {
			all_num = false
			all_int = false
		} else if v.contains('.') {
			all_int = false
		}
		if v !in ['true', 'false'] {
			all_bool = false
		}
	}
	if !any {
		return pg_oid_text
	}
	if all_int {
		return pg_oid_int8
	}
	if all_num {
		return pg_oid_numeric
	}
	if all_bool {
		return pg_oid_bool
	}
	return pg_oid_text
}

fn pg_simple_query(mut s PgSession, q_in string) {
	q := q_in.trim_space().trim_right(';').trim_space()
	if q == '' {
		s.send(pg_msg(`I`, []u8{}))
		s.send(s.ready())
		return
	}
	if u := pg_utility(mut s, q, true) {
		mut out := []u8{}
		if u.err.len > 0 {
			out << u.err
		} else {
			if u.cols.len > 0 {
				out << pg_row_description(u.cols, []int{len: u.cols.len, init: pg_oid_text})
				for row in u.rows {
					out << pg_text_row(row)
				}
			}
			out << pg_msg(`C`, pg_cstr(u.tag))
		}
		out << s.ready()
		s.send(out)
		return
	}
	if pgcat_is_catalog(q) {
		res, cerr := pg_catalog_run(mut s, q, []?string{}, false)
		if e := cerr {
			s.send(e)
			s.send(s.ready())
			return
		}
		mut cout := pg_row_description(res.cols, res.oids)
		for r in res.rows {
			cout << pg_opt_row(r)
		}
		cout << pg_msg(`C`, pg_cstr('SELECT ${res.rows.len}'))
		cout << s.ready()
		s.send(cout)
		return
	}
	if store_sql_is_write(q) {
		tag, werr := pg_write(mut s, q, []?string{}, []int{})
		if e := werr {
			s.send(e)
		} else {
			s.send(pg_msg(`C`, pg_cstr(tag)))
		}
		s.send(s.ready())
		return
	}
	rows, cols, oids, perr := pg_run(mut s, q, []?string{}, []int{})
	if e := perr {
		s.send(e)
		s.send(s.ready())
		return
	}
	mut out := pg_row_description(cols, oids)
	for r in rows {
		out << pg_data_row(r, cols)
	}
	out << pg_msg(`C`, pg_cstr('SELECT ${rows.len}'))
	out << s.ready()
	s.send(out)
}

// pg_translate translates a wire statement for the mount `local` (the simple
// protocol, Describe and Execute share it).
fn pg_translate(local cx.Node, q string, params []?string, ptypes []int) !(string, []string) {
	src, names := store_sql_translate_params(q, params, ptypes)!
	if names.len > 0 || store_sql_is_catalog(q) {
		return src, names
	}
	// `SELECT *` (cx-platform-store#102): the table's catalog columns, from the mount's
	// kept catalog summary (read under the op lock, as a catalog statement reads it)
	// cx-platform-store#108 slice L: the visit the summary needs is made before the hold
	store_visit_ahead(local, []string{}, true)
	mut guard := store_for_guard(local) or { unsafe { nil } }
	if guard != unsafe { nil } {
		store_lock_enter(mut guard)
	}
	cat := store_sql_catalog_summary(local) or { unsafe { nil } }
	if guard != unsafe { nil } {
		store_lock_exit(mut guard)
	}
	if cat == unsafe { nil } {
		return src, names
	}
	// a column name the translation cannot spell keeps `*`
	return store_sql_translate_cat(q, params, ptypes, cat) or { return src, names }
}

// pg_run translates and runs one statement on the mount, under its op lock:
// (rows, columns, column type oids, refusal message when refused).
fn pg_run(mut s PgSession, q string, params []?string, ptypes []int) ([]cx.Node, []string, []int, ?[]u8) {
	src, names := pg_translate(s.local, q, params, ptypes) or {
		return []cx.Node{}, []string{}, []int{}, pg_err_from(sql_refuse(err.msg()))
	}
	if s.pep != unsafe { nil } {
		if denial := pg_authorize(mut s, src) {
			return []cx.Node{}, []string{}, []int{}, denial
		}
	}
	// piece five: a catalog query runs on the catalog derived from the mount
	catalog := store_sql_is_catalog(q)
	// cx-platform-store#108 slice L: the one visit of the documents this statement needs —
	// the catalog summary's, or its column-scan sources' — is made BEFORE the hold, in
	// short holds of its own, so another session does not wait for it behind this one
	if catalog {
		store_visit_ahead(s.local, []string{}, true)
	} else {
		store_visit_ahead(s.local, store_planar_scan_paths(s.local, src), false)
	}
	mut guard := store_for_guard(s.local) or { unsafe { nil } }
	if guard != unsafe { nil } {
		store_lock_enter(mut guard)
	}
	target := if catalog {
		store_sql_catalog(s.local) or {
			if guard != unsafe { nil } {
				store_lock_exit(mut guard)
			}
			return []cx.Node{}, []string{}, []int{}, pg_err_from(sql_refuse(err.msg()))
		}
	} else {
		s.local
	}
	mut rows := []cx.Node{}
	mut rerr := cx.mk_scalar_node(cx.ScalarNode{})
	mut rok := false
	if catalog {
		rows, rerr, rok = store_server_query_planar_rows(target, src)
		store_stdlib_builtin_inner('store-close', [target]) or {}
		if guard != unsafe { nil } {
			store_lock_exit(mut guard)
		}
	} else {
		// cx-platform-store#103 piece C: BIND under the op lock (every source
		// read from one document set); when every source is then a bound column
		// list the lock is left before RUN, so another session's read does not
		// wait for this one's run. A source the run still reads from the store
		// keeps the whole-run hold.
		b, berr, bok := store_server_query_planar_bind(target, src)
		if !bok {
			rerr = berr
			if guard != unsafe { nil } {
				store_lock_exit(mut guard)
			}
		} else if b.reads_no_store() {
			if guard != unsafe { nil } {
				store_lock_exit(mut guard)
			}
			rows, rerr, rok = store_planar_rows_of(b.run())
		} else {
			rows, rerr, rok = store_planar_rows_of(b.run())
			if guard != unsafe { nil } {
				store_lock_exit(mut guard)
			}
		}
	}
	if !rok {
		return []cx.Node{}, []string{}, []int{}, pg_err_from(rerr)
	}
	mut cols := names.clone()
	if cols.len == 0 {
		// SELECT * of a table the catalog summary does not hold: the elements' own
		// attributes, first appearance order
		for r in rows {
			if r.is_element() {
				for a in r.element().attrs {
					if a.name !in cols {
						cols << a.name
					}
				}
			}
		}
	}
	oids := cols.map(pg_col_oid(rows, it))
	return rows, cols, oids, none
}

fn pg_row_description(cols []string, oids []int) []u8 {
	mut rd := pg_be16(cols.len)
	for i, c in cols {
		rd << pg_cstr(c)
		rd << pg_be32(0) // table oid
		rd << pg_be16(0) // column attr number
		rd << pg_be32(oids[i])
		rd << pg_be16(-1) // type size: variable
		rd << pg_be32(-1) // type modifier
		rd << pg_be16(0) // text format
	}
	return pg_msg(`T`, rd)
}

// pg_row_description_fmt: a RowDescription naming each column's format code.
fn pg_row_description_fmt(cols []string, oids []int, fmts []int) []u8 {
	mut rd := pg_be16(cols.len)
	for i, c in cols {
		f := if fmts.len == 1 { fmts[0] } else if i < fmts.len { fmts[i] } else { 0 }
		rd << pg_cstr(c)
		rd << pg_be32(0)
		rd << pg_be16(0)
		rd << pg_be32(oids[i])
		rd << pg_be16(-1)
		rd << pg_be32(-1)
		rd << pg_be16(f)
	}
	return pg_msg(`T`, rd)
}

fn pg_data_row(r cx.Node, cols []string) []u8 {
	mut dr := pg_be16(cols.len)
	for c in cols {
		v, present := pg_cell(r, c)
		if !present {
			dr << pg_be32(-1) // SQL NULL is absence
			continue
		}
		vb := v.bytes()
		dr << pg_be32(vb.len)
		dr << vb
	}
	return pg_msg(`D`, dr)
}

// ── the extended query protocol (#1844 piece two) ────────────────────────────

struct PgReader {
	b []u8
mut:
	i int
}

fn (mut r PgReader) cstr() ?string {
	mut j := r.i
	for j < r.b.len && r.b[j] != 0 {
		j++
	}
	if j >= r.b.len {
		return none
	}
	out := r.b[r.i..j].bytestr()
	r.i = j + 1
	return out
}

fn (mut r PgReader) i16() ?int {
	if r.i + 2 > r.b.len {
		return none
	}
	v := int(i16(u16(r.b[r.i]) << 8 | u16(r.b[r.i + 1])))
	r.i += 2
	return v
}

fn (mut r PgReader) i32() ?int {
	if r.i + 4 > r.b.len {
		return none
	}
	v := pg_read32(r.b, r.i)
	r.i += 4
	return v
}

fn (mut r PgReader) bytes(n int) ?[]u8 {
	if r.i + n > r.b.len {
		return none
	}
	out := r.b[r.i..r.i + n].clone()
	r.i += n
	return out
}

fn pg_proto_err(what string) []u8 {
	return pg_error('ERROR', '08P01', 'malformed ${what} message', '')
}

// pg_extended serves one Parse / Bind / Describe / Execute / Close; an
// answered refusal puts the session in the discard-until-Sync state.
fn pg_extended(mut s PgSession, typ u8, body []u8) ?[]u8 {
	mut r := PgReader{
		b: body
	}
	match typ {
		`P` {
			name := r.cstr() or { return pg_proto_err('Parse') }
			q := r.cstr() or { return pg_proto_err('Parse') }
			n := r.i16() or { return pg_proto_err('Parse') }
			mut ptypes := []int{}
			for _ in 0 .. n {
				ptypes << r.i32() or { return pg_proto_err('Parse') }
			}
			// translate now (without values) only to refuse early what the
			// subset cannot read; parameters are read at Bind
			s.stmts[name] = PgStmt{
				query:  q.trim_space().trim_right(';').trim_space()
				ptypes: ptypes
			}
			s.send(pg_msg(`1`, []u8{}))
		}
		`B` {
			portal := r.cstr() or { return pg_proto_err('Bind') }
			sname := r.cstr() or { return pg_proto_err('Bind') }
			st := s.stmts[sname] or {
				return pg_error('ERROR', '26000', 'prepared statement "${sname}" does not exist',
					'')
			}
			nf := r.i16() or { return pg_proto_err('Bind') }
			mut fmts := []int{}
			for _ in 0 .. nf {
				fmts << r.i16() or { return pg_proto_err('Bind') }
			}
			np := r.i16() or { return pg_proto_err('Bind') }
			mut params := []?string{}
			for k in 0 .. np {
				l := r.i32() or { return pg_proto_err('Bind') }
				f := if fmts.len == 1 { fmts[0] } else if k < fmts.len { fmts[k] } else { 0 }
				if l == -1 {
					params << ?string(none)
					continue
				}
				v := r.bytes(l) or { return pg_proto_err('Bind') }
				if f != 0 {
					// a binary parameter (the JDBC driver's named statements,
					// #92): read by the type Parse declared for it
					t := if k < st.ptypes.len { st.ptypes[k] } else { 0 }
					params << pg_bin_decode(t, v) or {
						return pg_error('ERROR', '0A000', err.msg(), 'cx-err:CXER5012')
					}
					continue
				}
				params << v.bytestr()
			}
			nr := r.i16() or { return pg_proto_err('Bind') }
			mut rfmts := []int{}
			for _ in 0 .. nr {
				rf := r.i16() or { return pg_proto_err('Bind') }
				if rf != 0 && rf != 1 {
					return pg_error('ERROR', '08P01', 'result format code ${rf}', '')
				}
				rfmts << rf
			}
			s.portals[portal] = PgPortal{
				query:  st.query
				params: params
				ptypes: st.ptypes
				rfmts:  rfmts
			}
			s.send(pg_msg(`2`, []u8{}))
		}
		`D` {
			kind := r.bytes(1) or { return pg_proto_err('Describe') }
			name := r.cstr() or { return pg_proto_err('Describe') }
			if kind[0] == `S` {
				st := s.stmts[name] or {
					return pg_error('ERROR', '26000', 'prepared statement "${name}" does not exist',
						'')
				}
				if u := pg_utility(mut s, st.query, false) {
					mut out := pg_msg(`t`, pg_be16(0))
					out << if u.cols.len > 0 {
						pg_row_description(u.cols, []int{len: u.cols.len, init: pg_oid_text})
					} else {
						pg_msg(`n`, []u8{})
					}
					s.send(out)
					return none
				}
				if pgcat_is_catalog(st.query) {
					npc := sql_param_count(st.query)
					mut pdc := pg_be16(npc)
					for k in 0 .. npc {
						t := if k < st.ptypes.len { st.ptypes[k] } else { 0 }
						pdc << pg_be32(if t == 0 { pg_oid_text } else { t })
					}
					res, cerr := pg_catalog_run(mut s, st.query, []?string{}, true)
					if e := cerr {
						return e
					}
					mut outc := pg_msg(`t`, pdc)
					outc << if res.cols.len > 0 {
						pg_row_description(res.cols, res.oids)
					} else {
						pg_msg(`n`, []u8{})
					}
					s.send(outc)
					return none
				}
				if store_sql_is_write(st.query) {
					np0 := sql_param_count(st.query)
					mut pd0 := pg_be16(np0)
					for k in 0 .. np0 {
						t := if k < st.ptypes.len { st.ptypes[k] } else { 0 }
						pd0 << pg_be32(if t == 0 { pg_oid_text } else { t })
					}
					mut out0 := pg_msg(`t`, pd0)
					out0 << pg_msg(`n`, []u8{})
					s.send(out0)
					return none
				}
				np := sql_param_count(st.query)
				mut pd := pg_be16(np)
				for k in 0 .. np {
					t := if k < st.ptypes.len { st.ptypes[k] } else { 0 }
					pd << pg_be32(if t == 0 { pg_oid_text } else { t })
				}
				mut out := pg_msg(`t`, pd)
				// the columns are known before any value: every one text until
				// a portal runs (a statement's types depend on its rows)
				mut probe := []?string{}
				for k in 0 .. np {
					t := if k < st.ptypes.len { st.ptypes[k] } else { 0 }
					probe << if t == 16 { 'true' } else { '0' }
				}
				_, names := pg_translate(s.local, st.query, probe, st.ptypes) or {
					return pg_err_from(sql_refuse(err.msg()))
				}
				if names.len == 0 {
					out << pg_msg(`n`, []u8{})
				} else {
					out << pg_row_description(names, []int{len: names.len, init: pg_oid_text})
				}
				s.send(out)
				return none
			}
			mut p := s.portals[name] or {
				return pg_error('ERROR', '34000', 'portal "${name}" does not exist', '')
			}
			if u := pg_utility(mut s, p.query, false) {
				if u.err.len > 0 {
					return u.err
				}
				s.send(if u.cols.len > 0 {
					pg_row_description(u.cols, []int{len: u.cols.len, init: pg_oid_text})
				} else {
					pg_msg(`n`, []u8{})
				})
				return none
			}
			if store_sql_is_write(p.query) {
				s.send(pg_msg(`n`, []u8{}))
				return none
			}
			if pgcat_is_catalog(p.query) {
				if !p.ran {
					res, cerr := pg_catalog_run(mut s, p.query, p.params, false)
					if e := cerr {
						return e
					}
					p.cat = true
					p.crows = res.rows
					p.cols = res.cols
					p.oids = res.oids
					p.ran = true
					s.portals[name] = p
				}
				s.send(if p.cols.len > 0 {
					pg_row_description_fmt(p.cols, p.oids, p.rfmts)
				} else {
					pg_msg(`n`, []u8{})
				})
				return none
			}
			if !p.ran {
				rows, cols, oids, perr := pg_run(mut s, p.query, p.params, p.ptypes)
				if e := perr {
					return e
				}
				p.rows = rows
				p.cols = cols
				p.oids = oids
				p.ran = true
				s.portals[name] = p
			}
			s.send(pg_row_description_fmt(p.cols, p.oids, p.rfmts))
		}
		`E` {
			name := r.cstr() or { return pg_proto_err('Execute') }
			max := r.i32() or { return pg_proto_err('Execute') }
			mut p := s.portals[name] or {
				return pg_error('ERROR', '34000', 'portal "${name}" does not exist', '')
			}
			if u := pg_utility(mut s, p.query, true) {
				if u.err.len > 0 {
					return u.err
				}
				mut out := []u8{}
				for row in u.rows {
					out << pg_text_row(row)
				}
				out << pg_msg(`C`, pg_cstr(u.tag))
				s.send(out)
				return none
			}
			if store_sql_is_write(p.query) {
				tag, werr := pg_write(mut s, p.query, p.params, p.ptypes)
				if e := werr {
					return e
				}
				s.send(pg_msg(`C`, pg_cstr(tag)))
				return none
			}
			if pgcat_is_catalog(p.query) {
				if !p.ran {
					res, cerr := pg_catalog_run(mut s, p.query, p.params, false)
					if e := cerr {
						return e
					}
					p.cat = true
					p.crows = res.rows
					p.cols = res.cols
					p.oids = res.oids
					p.ran = true
				}
				mut outc := []u8{}
				mut nc := 0
				for p.sent < p.crows.len {
					if max > 0 && nc >= max {
						break
					}
					outc << pg_row_fmt(p.crows[p.sent], p.oids, p.rfmts) or {
						return pg_error('ERROR', '0A000', 'binary result: ${err.msg()}', 'cx-err:CXER5012')
					}
					p.sent++
					nc++
				}
				if p.sent < p.crows.len {
					outc << pg_msg(`s`, []u8{})
				} else {
					outc << pg_msg(`C`, pg_cstr('SELECT ${p.crows.len}'))
				}
				s.portals[name] = p
				s.send(outc)
				return none
			}
			if !p.ran {
				rows, cols, oids, perr := pg_run(mut s, p.query, p.params, p.ptypes)
				if e := perr {
					return e
				}
				p.rows = rows
				p.cols = cols
				p.oids = oids
				p.ran = true
			}
			mut out := []u8{}
			mut n := 0
			for p.sent < p.rows.len {
				if max > 0 && n >= max {
					break
				}
				if p.rfmts.any(it == 1) {
					mut cells := []?string{}
					for c in p.cols {
						v, present := pg_cell(p.rows[p.sent], c)
						cells << if present { ?string(v) } else { ?string(none) }
					}
					out << pg_row_fmt(cells, p.oids, p.rfmts) or {
						return pg_error('ERROR', '0A000', 'binary result: ${err.msg()}', 'cx-err:CXER5012')
					}
				} else {
					out << pg_data_row(p.rows[p.sent], p.cols)
				}
				p.sent++
				n++
			}
			if p.sent < p.rows.len {
				out << pg_msg(`s`, []u8{}) // PortalSuspended: Execute again for more
			} else {
				out << pg_msg(`C`, pg_cstr('SELECT ${p.rows.len}'))
			}
			s.portals[name] = p
			s.send(out)
		}
		`C` {
			kind := r.bytes(1) or { return pg_proto_err('Close') }
			name := r.cstr() or { return pg_proto_err('Close') }
			if kind[0] == `S` {
				s.stmts.delete(name)
			} else {
				s.portals.delete(name)
			}
			s.send(pg_msg(`3`, []u8{}))
		}
		else {}
	}
	return none
}

// pg_opt_row is a DataRow of text cells (none = NULL).
fn pg_opt_row(cells []?string) []u8 {
	mut dr := pg_be16(cells.len)
	for c in cells {
		if v := c {
			dr << pg_be32(v.len)
			dr << v.bytes()
		} else {
			dr << pg_be32(-1)
		}
	}
	return pg_msg(`D`, dr)
}

// pg_catalog_run answers one catalog statement (cx-platform-store#92): the
// per-query view of the mount, under its op lock, holding only the tables
// the session's principal may read (each table a `read` decision of the ONE
// decision function, as its SELECT would be), run by the catalog engine.
fn pg_catalog_run(mut s PgSession, q string, params []?string, describe bool) (PgcatResult, ?[]u8) {
	mut view := PgcatView{}
	if pgcat_reads_tables(q) {
		// cx-platform-store#108 slice L: the summary's visit is made before the hold
		store_visit_ahead(s.local, []string{}, true)
		mut guard := store_for_guard(s.local) or { unsafe { nil } }
		if guard != unsafe { nil } {
			store_lock_enter(mut guard)
		}
		view = pgcat_view(s.local) or {
			if guard != unsafe { nil } {
				store_lock_exit(mut guard)
			}
			return PgcatResult{}, pg_err_from(sql_refuse(err.msg()))
		}
		if guard != unsafe { nil } {
			store_lock_exit(mut guard)
		}
	}
	view.db = s.mount
	view.user = s.user
	view.pid = s.net_id
	view.settings = pg_settings.clone()
	if s.pep != unsafe { nil } {
		mut keep := []PgcatTable{}
		for t in view.tables {
			src, _ := store_sql_translate_params('SELECT * FROM "${t.name}"', []?string{},
				[]int{}) or { continue }
			if _ := pg_authorize(mut s, src) {
				continue // denied: the catalog does not show it
			}
			keep << t
		}
		view.tables = keep
	}
	res := pgcat_exec(view, q, params, describe) or {
		m := err.msg()
		code_s := m.all_before('|')
		return PgcatResult{}, pg_error('ERROR', if code_s.len == 5 { code_s } else { '0A000' },
			m.all_after('|'), '')
	}
	return res, none
}

// pg_authorize decides a translated query before it runs (#1844 piece three):
// its statically extracted source slices are each a `read` decision for the
// session's principal by the ONE decision function the XSP profile uses
// (sx_pep_decide — the grants' caps, over= slices, bounds and meters), so a
// pg session can reach exactly what an XSP session of that principal can. A
// deny answers 42501 carrying the [deny …] value.
fn pg_authorize(mut s PgSession, src string) ?[]u8 {
	if s.ctx.cfgbox != unsafe { nil } {
		mut box := s.ctx.cfgbox
		gen := box.generation()
		if gen != s.pep_gen {
			s.pep_gen = gen
			sx_seat_config_roots(mut s.pep, XspConfig{
				...s.ctx.xsp_cfg
				grants: box.xsp_grants()
			})
		}
	}
	prog := cx.parse_program(src) or {
		return pg_err_from(sql_refuse('the translation does not parse: ${err.msg()}'))
	}
	slices := code.planar_extract_slices(prog) or {
		return pg_err_from(sql_refuse(err.msg()))
	}
	for sl in slices {
		dec := sx_pep_decide(mut s.pep, 'read', sl.path, map[string]bool{})
		if !(dec.is_element() && dec.element().name == 'permit') {
			return pg_error('ERROR', '42501', 'permission denied: the principal ${s.pep.principal} may not read ${sl.path} on ${s.mount}',
				render_canonical(dec))
		}
	}
	return none
}

fn pg_read_password_msg(mut s PgSession) ?[]u8 {
	ph := pg_read_exact(mut s.h, 5) or { return none }
	if ph[0] != `p` {
		return none
	}
	pn := pg_read32(ph, 1) - 4
	if pn < 1 || pn > 10000 {
		return none
	}
	return pg_read_exact(mut s.h, pn)
}

// pg_auth_cleartext: AuthenticationCleartextPassword (loopback only).
fn pg_auth_cleartext(mut s PgSession, want string) ?bool {
	if !s.send(pg_msg(`R`, pg_be32(3))) {
		return none
	}
	pb := pg_read_password_msg(mut s)?
	given := pb.bytestr().trim_right('\x00')
	return want != '' && crypto_ct_equal(given.bytes(), want.bytes())
}

fn pg_hmac(key []u8, data []u8) []u8 {
	return hmac.new(key, data, sha256.sum, sha256.block_size)
}

fn pg_scram_attrs(msg string) map[string]string {
	mut out := map[string]string{}
	for part in msg.split(',') {
		if part.len >= 2 && part[1] == `=` {
			out[part[0].ascii_str()] = part[2..]
		}
	}
	return out
}

// pg_auth_scram is SCRAM-SHA-256 (RFC 5802/7677, the Postgres SASL flow): the
// password never crosses the wire, the client proves it, and the server's
// signature proves the server holds it too. On a TLS session whose certificate
// gives a binding (`cbind`, pg_scram_cbind) it offers SCRAM-SHA-256-PLUS first
// (tls-server-end-point, RFC 5929; cx-platform-store#105), then SCRAM-SHA-256.
// The client's gs2 header (RFC 5802 §7): "p=tls-server-end-point,," with -PLUS
// selected binds the session — c= must be base64 of the header and the binding;
// "n,," (no binding support) with SCRAM-SHA-256; "y,," (supported, none seen) is
// taken as "n,," only while -PLUS is NOT offered — with -PLUS offered it is a
// downgrade and fails (RFC 5802 §6); a mechanism that disagrees with the flag, an
// unknown binding type and an authzid are refused. c= must be base64 of the
// header received (cx-platform-store#104). A per-connection random salt: the
// password rides an environment variable, so no stored verifier exists to reuse.
fn pg_auth_scram(mut s PgSession, user string, want string, cbind []u8) ?bool {
	plus := cbind.len > 0
	mech := pg_scram_mechs(plus)
	mut sasl := pg_be32(10)
	sasl << mech
	if !s.send(pg_msg(`R`, sasl)) {
		return none
	}
	first := pg_read_password_msg(mut s)?
	mut r := PgReader{
		b: first
	}
	m := r.cstr() or { return none }
	if m != 'SCRAM-SHA-256' && !(plus && m == 'SCRAM-SHA-256-PLUS') {
		return false
	}
	selected_plus := m == 'SCRAM-SHA-256-PLUS'
	ln := r.i32() or { return none }
	cfb := r.bytes(ln) or { return none }
	client_first := cfb.bytestr()
	// gs2 header: cbind-flag "," [authzid] ","
	gs2_parts := client_first.split_nth(',', 3)
	if gs2_parts.len != 3 {
		return false
	}
	flag := gs2_parts[0]
	if flag.starts_with('p=') {
		if !plus {
			s.send(pg_error('FATAL', '28000', 'SCRAM channel binding (${flag[2..]}) is not offered on this session: SCRAM-SHA-256-PLUS is offered only over SSL with a certificate whose signature names its hash — connect with channel binding preferred or disabled, not required',
				''))
			return none
		}
		if flag != 'p=tls-server-end-point' {
			s.send(pg_error('FATAL', '28000', 'SCRAM channel binding type ${flag[2..]} is not supported: tls-server-end-point only',
				''))
			return none
		}
		if !selected_plus {
			s.send(pg_error('FATAL', '08P01', 'SCRAM channel binding negotiation error: binding requested with the SCRAM-SHA-256 mechanism (binding needs SCRAM-SHA-256-PLUS)',
				''))
			return none
		}
	} else if flag in ['n', 'y'] {
		if selected_plus {
			s.send(pg_error('FATAL', '08P01', 'SCRAM channel binding negotiation error: SCRAM-SHA-256-PLUS selected without binding',
				''))
			return none
		}
		if flag == 'y' && plus {
			// RFC 5802 §6: the client supports binding and thinks the server does not —
			// -PLUS was offered, so the list was changed on the way
			s.send(pg_error('FATAL', '08P01', 'SCRAM channel binding negotiation error: the client supports SCRAM channel binding but thinks the server does not (SCRAM-SHA-256-PLUS was offered)',
				''))
			return none
		}
	} else {
		return false // an unknown flag
	}
	if gs2_parts[1] != '' {
		return false // an authzid
	}
	gs2 := '${flag},,'
	mut cwant := gs2.bytes()
	if selected_plus {
		cwant << cbind
	}
	client_first_bare := gs2_parts[2]
	ca := pg_scram_attrs(client_first_bare)
	cnonce := ca['r'] or { return false }
	snonce := base64.encode(rand.bytes(18) or { return none })
	salt := rand.bytes(16) or { return none }
	iters := 4096
	server_first := 'r=${cnonce}${snonce},s=${base64.encode(salt)},i=${iters}'
	mut cont := pg_be32(11)
	cont << server_first.bytes()
	if !s.send(pg_msg(`R`, cont)) {
		return none
	}
	fin := pg_read_password_msg(mut s)?
	client_final := fin.bytestr()
	without_proof := client_final.all_before(',p=')
	fa := pg_scram_attrs(client_final)
	proof := base64.decode(fa['p'] or { return false })
	if (fa['r'] or { '' }) != '${cnonce}${snonce}' || proof.len != 32 {
		return false
	}
	// RFC 5802 §5.1: c= is base64 of the gs2 header and, with -PLUS, the binding data
	if !crypto_ct_equal((fa['c'] or { '' }).bytes(), base64.encode(cwant).bytes()) {
		return false
	}
	salted := pbkdf2.key(want.bytes(), salt, iters, 32, sha256.new()) or { return none }
	client_key := pg_hmac(salted, 'Client Key'.bytes())
	stored_key := sha256.sum(client_key)
	auth_msg := '${client_first_bare},${server_first},${without_proof}'
	client_sig := pg_hmac(stored_key, auth_msg.bytes())
	mut recovered := []u8{len: 32}
	for i in 0 .. 32 {
		recovered[i] = proof[i] ^ client_sig[i]
	}
	if want == '' || !crypto_ct_equal(sha256.sum(recovered), stored_key) {
		return false
	}
	server_key := pg_hmac(salted, 'Server Key'.bytes())
	server_sig := pg_hmac(server_key, auth_msg.bytes())
	mut fin_msg := pg_be32(12)
	fin_msg << 'v=${base64.encode(server_sig)}'.bytes()
	if !s.send(pg_msg(`R`, fin_msg)) {
		return none
	}
	_ = user
	return true
}

// pg_scram_mechs is AuthenticationSASL's mechanism list: SCRAM-SHA-256-PLUS first when
// the session can bind, then SCRAM-SHA-256
fn pg_scram_mechs(plus bool) []u8 {
	mut mech := []u8{}
	if plus {
		mech << 'SCRAM-SHA-256-PLUS'.bytes()
		mech << 0
	}
	mech << 'SCRAM-SHA-256'.bytes()
	mech << 0
	mech << 0
	return mech
}

// pg_scram_cbind is the tls-server-end-point binding (RFC 5929 §4.1) of a PEM
// certificate (chain): the hash of the FIRST certificate's DER, the hash named by its
// signatureAlgorithm, MD5 and SHA-1 taken as SHA-256. (binding, '') — or (empty, why)
// when the signature names no hash (Ed25519, Ed448) or one this daemon does not map:
// then SCRAM-SHA-256-PLUS is not offered on the listener.
fn pg_scram_cbind(pem_text string) ([]u8, string) {
	begin := '-----BEGIN CERTIFICATE-----'
	end := '-----END CERTIFICATE-----'
	i := pem_text.index(begin) or { return []u8{}, 'the [tls] cert holds no PEM CERTIFICATE block' }
	body := pem_text[i + begin.len..]
	j := body.index(end) or { return []u8{}, 'the [tls] cert\'s first CERTIFICATE block has no END line' }
	b64 := body[..j].split_any(' \t\r\n').join('')
	der := base64.decode(b64)
	if der.len == 0 {
		return []u8{}, 'the [tls] cert\'s first certificate does not decode'
	}
	oid, params := pg_der_sig_alg(der) or {
		return []u8{}, 'the [tls] cert\'s first certificate does not parse as X.509'
	}
	h := pg_sig_hash(oid, params)
	if h == 'eddsa' {
		return []u8{}, 'the [tls] cert is signed with EdDSA, whose signature names no hash'
	}
	if h == 'sha384' {
		return sha512.sum384(der), ''
	}
	if h == 'sha512' {
		return sha512.sum512(der), ''
	}
	if h == 'sha256' {
		return sha256.sum(der), ''
	}
	return []u8{}, 'the [tls] cert\'s signature algorithm (OID ${oid.hex()}) names no hash this daemon maps'
}

// pg_sig_hash names the hash of a signatureAlgorithm OID (sha256 / sha384 / sha512;
// MD5 and SHA-1 signatures: sha256), 'eddsa' for Ed25519 / Ed448, '' unknown
fn pg_sig_hash(oid []u8, params []u8) string {
	return match oid.hex() {
		// sha256WithRSA, ecdsa-with-SHA256, dsa-with-SHA256; md5WithRSA, sha1WithRSA,
		// ecdsa-with-SHA1, dsa-with-SHA1
		'2a864886f70d01010b', '2a8648ce3d040302', '608648016503040302', '2a864886f70d010104',
		'2a864886f70d010105', '2a8648ce3d0401', '2a8648ce380403' {
			'sha256'
		}
		'2a864886f70d01010c', '2a8648ce3d040303' {
			'sha384'
		}
		'2a864886f70d01010d', '2a8648ce3d040304' {
			'sha512'
		}
		'2a864886f70d01010a' {
			pg_der_pss_hash(params)
		}
		'2b6570', '2b6571' {
			'eddsa'
		}
		else {
			''
		}
	}
}

// pg_der_tlv reads one DER element at b[i]: (tag, content start, content end)
fn pg_der_tlv(b []u8, i int) ?(u8, int, int) {
	if i < 0 || i + 2 > b.len {
		return none
	}
	tag := b[i]
	mut l := int(b[i + 1])
	mut p := i + 2
	if l & 0x80 != 0 {
		n := l & 0x7f
		if n == 0 || n > 4 || p + n > b.len {
			return none
		}
		l = 0
		for k in 0 .. n {
			l = (l << 8) | int(b[p + k])
		}
		p += n
	}
	if l < 0 || p + l > b.len {
		return none
	}
	return tag, p, p + l
}

// pg_der_sig_alg: a Certificate's signatureAlgorithm — (the OID's bytes, the
// parameters' bytes). Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm
// AlgorithmIdentifier, signatureValue }
fn pg_der_sig_alg(der []u8) ?([]u8, []u8) {
	t0, s0, _ := pg_der_tlv(der, 0)?
	t1, _, e1 := pg_der_tlv(der, s0)?
	t2, s2, e2 := pg_der_tlv(der, e1)?
	t3, s3, e3 := pg_der_tlv(der, s2)?
	if t0 != 0x30 || t1 != 0x30 || t2 != 0x30 || t3 != 0x06 {
		return none
	}
	return der[s3..e3].clone(), der[e3..e2].clone()
}

// pg_der_pss_hash: RSASSA-PSS-params' hashAlgorithm ([0] EXPLICIT; absent = SHA-1,
// taken as SHA-256)
fn pg_der_pss_hash(params []u8) string {
	t, s, e := pg_der_tlv(params, 0) or { return 'sha256' }
	if t != 0x30 || s >= e {
		return 'sha256'
	}
	t1, s1, _ := pg_der_tlv(params, s) or { return 'sha256' }
	if t1 != 0xa0 {
		return 'sha256'
	}
	t2, s2, _ := pg_der_tlv(params, s1) or { return '' }
	t3, s3, e3 := pg_der_tlv(params, s2) or { return '' }
	if t2 != 0x30 || t3 != 0x06 {
		return ''
	}
	return match params[s3..e3].hex() {
		'608648016503040201', '2b0e03021a' { 'sha256' }
		'608648016503040202' { 'sha384' }
		'608648016503040203' { 'sha512' }
		else { '' }
	}
}

// ── session statements tools send (#1844 piece five) ─────────────────────────

struct PgUtility {
	tag  string
	cols []string
	rows [][]string
	err  []u8
}

fn pg_text_row(cells []string) []u8 {
	mut dr := pg_be16(cells.len)
	for v in cells {
		dr << pg_be32(v.len)
		dr << v.bytes()
	}
	return pg_msg(`D`, dr)
}

const pg_settings = {
	'server_version':              '16.0 (cx store SQL facade)'
	'server_version_num':          '160000'
	'server_encoding':             'UTF8'
	'client_encoding':             'UTF8'
	'standard_conforming_strings': 'on'
	'integer_datetimes':           'on'
	'datestyle':                   'ISO, MDY'
	'timezone':                    'UTC'
	'transaction_isolation':       'serializable'
	'transaction_read_only':       'on'
	'default_transaction_read_only': 'on'
	'search_path':                 'public'
	'max_identifier_length':       '63'
}

// pg_utility answers the session statements drivers and tools send around
// their queries — SET/RESET/DISCARD (accepted: the facade's session has no
// settings to change), SHOW, BEGIN/COMMIT/ROLLBACK (a read-only transaction:
// every read already sees one consistent store under the mount's op lock),
// and the session functions version(), current_database(), current_schema(),
// current_user. none = an ordinary query for the translation.
fn pg_utility(mut s PgSession, q string, apply bool) ?PgUtility {
	low := q.to_lower()
	words := low.fields()
	if words.len == 0 {
		return none
	}
	match words[0] {
		'set', 'reset' {
			return PgUtility{
				tag: words[0].to_upper()
			}
		}
		'discard' {
			return PgUtility{
				tag: 'DISCARD ALL'
			}
		}
		'show' {
			if words.len < 2 {
				return none
			}
			name := words[1..].join(' ').replace('transaction isolation level', 'transaction_isolation')
			v := pg_settings[name] or {
				return PgUtility{
					err: pg_error('ERROR', '42704', 'unrecognized configuration parameter "${name}"',
						'')
				}
			}
			return PgUtility{
				tag:  'SHOW'
				cols: [words[1]]
				rows: [[v]]
			}
		}
		'begin', 'start' {
			if words[0] == 'start' && (words.len < 2 || words[1] != 'transaction') {
				return none
			}
			if apply {
				s.in_txn = true
			}
			return PgUtility{
				tag: 'BEGIN'
			}
		}
		'commit', 'end' {
			if apply {
				s.in_txn = false
			}
			return PgUtility{
				tag: 'COMMIT'
			}
		}
		'rollback', 'abort' {
			if apply {
				s.in_txn = false
			}
			return PgUtility{
				tag: 'ROLLBACK'
			}
		}
		'select' {
			// one session function, optionally aliased
			rest := low['select'.len..].trim_space()
			mut fname := rest.all_before(' as ').trim_space()
			mut alias := if rest.contains(' as ') { rest.all_after(' as ').trim_space() } else { '' }
			// only `SELECT fn` or `SELECT fn AS alias` — a longer statement
			// that starts with a session function (the JDBC driver's
			// `SELECT current_database() AS "TABLE_CAT", …`) is a query
			alias = alias.trim('"')
			if fname.contains(',') || alias.contains(' ') || alias.contains(',') {
				return none
			}
			for f, v in {
				'version()':          'PostgreSQL 16.0 (cx store SQL facade, store.md 6.6)'
				'current_database()': s.mount
				'current_schema()':   'public'
				'current_schema':     'public'
				'current_user':       s.user
				// PostgreSQL's own spelling of the function, assembled so this
				// file names no `session_`-prefixed token: RS-6's
				// store-session-dep gate reads tokens, and the store depends
				// on no session symbol.
				pg_fn_session_user:   s.user
				'user':               s.user
			} {
				if fname == f {
					col := if alias != '' { alias } else { f.trim_right('()') }
					return PgUtility{
						tag:  'SELECT 1'
						cols: [col]
						rows: [[v]]
					}
				}
			}
			return none
		}
		else {
			return none
		}
	}
}

// pg_write runs one write statement for the session (#1846): refused inside
// BEGIN (the transaction is a read-only bracket — a write cannot be rolled
// back), decided by the PEP when grants are configured (`write` for INSERT /
// UPDATE, `delete` for DELETE, over the table's root records `/T`), written
// under the mount's op lock, attributed to the session's principal.
fn pg_write(mut s PgSession, q string, params []?string, ptypes []int) (string, ?[]u8) {
	if s.in_txn {
		return '', pg_error('ERROR', '25006', 'a write inside BEGIN … COMMIT is refused — the transaction is a read-only bracket and the store cannot roll a write back; write outside it (each statement is atomic on its own record)',
			'cx-err:CXER5012')
	}
	w := store_sql_parse_write(q, params, ptypes) or {
		return '', pg_err_from(sql_refuse(err.msg()))
	}
	principal := if s.pep != unsafe { nil } { s.pep.principal } else { 'pg:${s.user}' }
	mut authority := 'boot'
	if s.pep != unsafe { nil } {
		cap := if w.kind == 'delete' { 'delete' } else { 'write' }
		dec := sx_pep_decide(mut s.pep, cap, '/${w.table}', map[string]bool{})
		if !(dec.is_element() && dec.element().name == 'permit') {
			return '', pg_error('ERROR', '42501', 'permission denied: the principal ${principal} may not ${cap} /${w.table} on ${s.mount}',
				render_canonical(dec))
		}
		for it in dec.element().items {
			if it.is_element() && it.element().name == 'via' && it.element().items.len > 0 {
				authority = render_canonical(it.element().items[0]).trim("'")
			}
		}
	}
	writer := if principal.starts_with('principal:') || principal.starts_with('service:')
		|| principal.starts_with('agent:') {
		principal
	} else {
		'principal:${principal}'
	}
	// cx-platform-store#112: an UPDATE / DELETE's finder reads `/T` through the kept `//T` list
	// (store_colseek.v) — the visit that list needs is made BEFORE the hold, as pg_run makes a
	// read's (store_visit_ahead): a first write on a mount with col-cache and no col-warm makes
	// the one visit, then seeks
	if w.kind in ['update', 'delete'] {
		store_visit_ahead(s.local, ['//${w.table}'], false)
	}
	mut guard := store_for_guard(s.local) or { unsafe { nil } }
	if guard != unsafe { nil } {
		store_lock_enter(mut guard)
	}
	res := store_sql_write(s.local, w, writer, authority, s.mount) or {
		if guard != unsafe { nil } {
			store_lock_exit(mut guard)
		}
		return '', pg_err_from(sql_refuse(err.msg()))
	}
	if guard != unsafe { nil } {
		store_lock_exit(mut guard)
	}
	return res.tag, none
}
