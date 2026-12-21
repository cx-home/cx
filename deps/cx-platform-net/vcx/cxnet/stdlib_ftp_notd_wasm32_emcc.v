@[has_globals]
module cxnet

import code {
	cap_guard,
	el_attr_str,
	mk_err,
	net_err_is_timeout,
	net_join_host_port,
	net_map_get,
	net_map_get_ms,
	net_parse_tls_client_opts,
	net_dial_tcp_candidates,
	net_ssrf_check_all,
	net_tls_connect_config,
	secret_consume,
}
import cx
import net
import net.mbedtls
import sync
import time
import crypto.sha256
import io

// stdlib_ftp_notd_wasm32_emcc.v — the lines and octets beneath cx-platform/ftp
// (spec/03-approved/platform/ftp.md; cx-private #1458, RULED: 1430-e, 1430-c).
//
// THE SPLIT (ftp.md §3.1). Every DECISION the module makes — what a reply is,
// where a data connection may be dialed, whether the observed TLS is the
// declared posture, where a path resolves, which class a reply code is, what
// a resume plan is, whether an observation is inside a bound — is a pure def
// in stdlib/ftp.cx, graded by the hermetic corpus with no peer. What is here
// decides nothing: it dials over net's §4.5 guard, upgrades with net.md
// §3.6's mbedTLS (the one TLS `http` uses — never a second stack), writes a
// command line, frames ONE reply (RFC 959 §4.2's multiline form, bounded) and
// answers its text as data, and moves the octets of a data connection under
// the limits the caller passed, reporting what it saw and when.
//
// CAPABILITY. Every builtin below charges `net` at its own effect point,
// FIRST, before any argument is read (security.md §2.1; ftp.md §8), so the
// conformance corpus's empty grant sees CXER0271 for every verb. `connect`
// and `data-dial` then run net's §4.5 guard (resolve, the deny set, the
// scoped grant) and dial the address it pinned: the data connection is a
// dial like any other, and the grant covers it or it does not.
//
// THE CREDENTIAL never crosses a CX string: `ftp-login` consumes the resolved
// password (a string or a [?secret]) at the effect point and writes PASS
// itself; no answer of this file carries it.
//
// WASM. This file is excluded from the wasm32 build by its suffix; its twin
// `stdlib_ftp_d_wasm32_emcc.v` answers every builtin with the capability
// check and then CXER6800.

const ftp_code_session = 'cx-err:CXER6800'
const ftp_code_tls = 'cx-err:CXER6801'
const ftp_code_protocol = 'cx-err:CXER6804'
const ftp_code_name = 'cx-err:CXER6807'
const ftp_code_mode = 'cx-err:CXER6818'

// the reply-framing bounds: a reply is at most this many lines of at most
// this many octets — a multiline reply whose closing line never arrives is
// refused rather than read forever (ftp.md §2.1).
const ftp_reply_max_lines = 1000
const ftp_line_max_octets = 8192

@[heap]
struct FtpSess {
mut:
	id         int
	key        string
	host       string
	port       int
	root       string
	peer       string
	mode       string
	state      string // connected | open | lost | closed
	tls_name   string
	tls_opts   cx.Node
	timeout_ms i64
	conn       &net.TcpConn     = unsafe { nil }
	ssl        &mbedtls.SSLConn = unsafe { nil }
	rbuf       []u8
	est        cx.Node
	has_est    bool
	mu         &sync.Mutex = sync.new_mutex()
}

@[heap]
struct FtpData {
mut:
	id       int
	sess     int
	peer     string
	host     string
	port     int
	conn     &net.TcpConn     = unsafe { nil }
	listener &net.TcpListener = unsafe { nil }
	ssl      &mbedtls.SSLConn = unsafe { nil }
}

__global g_ftp_sessions = map[int]&FtpSess{}
__global g_ftp_keys = map[string]int{}
__global g_ftp_data = map[int]&FtpData{}
__global g_ftp_next = int(1)
__global g_ftp_mu = &sync.Mutex(unsafe { nil })

fn ftp_mu() &sync.Mutex {
	if isnil(g_ftp_mu) {
		g_ftp_mu = sync.new_mutex()
	}
	return g_ftp_mu
}

fn ftp_next_id() int {
	mut mu := ftp_mu()
	mu.lock()
	id := g_ftp_next
	g_ftp_next++
	mu.unlock()
	return id
}

// ── small builders ───────────────────────────────────────────────────

fn ftp_attr(n cx.Node, name string) string {
	if !n.is_element() {
		return ''
	}
	return el_attr_str(*n.element(), name)
}

fn ftp_attr_int(n cx.Node, name string, dflt i64) i64 {
	s := ftp_attr(n, name)
	if s == '' {
		return dflt
	}
	return s.i64()
}

fn ftp_sym(n cx.Node, name string) string {
	return ftp_attr(n, name).trim_left(':')
}

fn ftp_scalar_str(v cx.Node) string {
	if v.is_scalar_node() {
		return cx.scalar_value_str_public(v.scalar_node().value)
	}
	return ''
}

fn ftp_a(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

fn ftp_a_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_of(v)
		has_dtype: true
		dtype:     .int_type
	}
}

fn ftp_a_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn ftp_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn ftp_instant(t time.Time) string {
	u := t.as_utc()
	return '${u.year:04}-${u.month:02}-${u.day:02}T${u.hour:02}:${u.minute:02}:${u.second:02}Z'
}

fn ftp_address(b []u8) string {
	return 'sha2-256:' + sha256.sum(b).hex()
}

fn ftp_ms(opts cx.Node, key string, dflt i64) i64 {
	return net_map_get_ms(opts, key) or { dflt }
}

fn ftp_ip_of(addr string) string {
	// "1.2.3.4:21" or "[::1]:21" → the bare address
	mut a := addr
	if a.starts_with('[') {
		i := a.index(']') or { return a }
		return a[1..i]
	}
	i := a.last_index(':') or { return a }
	return a[..i]
}

fn ftp_resource(name string, args []cx.Node) string {
	if args.len > 0 && args[0].is_element() {
		h := ftp_attr(args[0], 'host')
		if h != '' {
			return '${h}:${ftp_attr_int(args[0], 'port', 21)}'
		}
	}
	return name
}

fn ftp_session_el(s &FtpSess) cx.Node {
	return ftp_el('ftp-session', [
		ftp_a_int('id', s.id),
		ftp_a('host', s.host),
		ftp_a_int('port', s.port),
		ftp_a('root', s.root),
		ftp_a('peer', s.peer),
		ftp_a_atom('mode', s.mode),
		ftp_a_atom('control', if isnil(s.ssl) { 'cleartext' } else { 'tls' }),
		ftp_a_atom('state', s.state),
	], [])
}

fn ftp_data_el(d &FtpData) cx.Node {
	return ftp_el('ftp-data', [
		ftp_a_int('id', d.id),
		ftp_a_int('session', d.sess),
		ftp_a('peer', d.peer),
		ftp_a('host', d.host),
		ftp_a_int('port', d.port),
		ftp_a_atom('protected', if isnil(d.ssl) { 'false' } else { 'true' }),
	], [])
}

fn ftp_lookup(n cx.Node) ?&FtpSess {
	id := int(ftp_attr_int(n, 'id', 0))
	if id == 0 {
		return none
	}
	mut mu := ftp_mu()
	mu.lock()
	defer {
		mu.unlock()
	}
	return g_ftp_sessions[id] or { return none }
}

fn ftp_data_lookup(n cx.Node) ?&FtpData {
	id := int(ftp_attr_int(n, 'id', 0))
	mut mu := ftp_mu()
	mu.lock()
	defer {
		mu.unlock()
	}
	return g_ftp_data[id] or { return none }
}

fn ftp_lost(mut s FtpSess, why string) cx.Node {
	s.state = 'lost'
	return mk_err(ftp_code_session, 'E_FTP_SESSION: the control connection to ${s.host}:${s.port} ${why} — the operation did not happen')
}

// ── the dispatch ─────────────────────────────────────────────────────

pub fn ftp_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('ftp-') {
		return none
	}
	if name !in ftp_gated_prims {
		return none
	}
	// ── the capability, first (security.md §2.1, ftp.md §8) ─────────────
	if d := cap_guard('net', ftp_resource(name, args)) {
		return d
	}
	return match name {
		'ftp-connect' { ftp_connect(args) }
		'ftp-exchange' { ftp_exchange(args) }
		'ftp-starttls' { ftp_starttls(args) }
		'ftp-login' { ftp_login(args) }
		'ftp-established' { ftp_established(args) }
		'ftp-close' { ftp_close(args) }
		'ftp-data-dial' { ftp_data_dial(args) }
		'ftp-data-listen' { ftp_data_listen(args) }
		'ftp-data-accept' { ftp_data_accept(args) }
		'ftp-data-secure' { ftp_data_secure(args) }
		'ftp-data-read' { ftp_data_read(args) }
		'ftp-data-write' { ftp_data_write(args) }
		'ftp-data-close' { ftp_data_close(args) }
		'ftp-test-server' { ftp_test_server_builtin(args) }
		'ftp-test-server-stop' { ftp_test_server_stop_builtin(args) }
		'ftp-test-server-file' { ftp_test_server_file_builtin(args) }
		else { none }
	}
}

fn ftp_need(args []cx.Node, n int, what string) ?cx.Node {
	if args.len < n {
		return mk_err(ftp_code_protocol, 'E_FTP_PROTOCOL: ${what} expects ${n} arguments')
	}
	return none
}

// ── the control connection ───────────────────────────────────────────

// ftp_tls_client — the CONTROL channel's handshake, keeping its session for
// the data channels (ftps_control_tls;
// https://github.com/cx-home/cx-platform-net/issues/30)
fn ftp_tls_client(s &FtpSess, mut tcp net.TcpConn) !&mbedtls.SSLConn {
	o := net_parse_tls_client_opts(s.tls_opts)
	cfg := net_tls_connect_config(o, '')
	name := if o.server_name != '' { o.server_name } else { s.tls_name }
	mut ssl := ftps_control_tls(cfg, name, mut tcp)!
	ssl.set_read_timeout(s.timeout_ms * time.millisecond)
	return ssl
}

// ftp_data_tls_client — a DATA channel's handshake, offering the control
// channel's session (ftps_data_tls)
fn ftp_data_tls_client(s &FtpSess, mut tcp net.TcpConn) !&mbedtls.SSLConn {
	o := net_parse_tls_client_opts(s.tls_opts)
	cfg := net_tls_connect_config(o, '')
	name := if o.server_name != '' { o.server_name } else { s.tls_name }
	mut ssl := ftps_data_tls(s.ssl, cfg, name, mut tcp)!
	ssl.set_read_timeout(s.timeout_ms * time.millisecond)
	return ssl
}

// ftp-connect (binding opts) — dial the control connection; under
// tls=:implicit the TLS handshake happens before a single FTP octet. A live
// session for the same binding is answered again (`state=:open`, the
// element `ftp-established` stored), never a second control connection; a
// lost one is closed and replaced.
fn ftp_connect(args []cx.Node) cx.Node {
	if e := ftp_need(args, 2, 'connect') {
		return e
	}
	b := args[0]
	opts := args[1]
	host := ftp_attr(b, 'host')
	implicit := ftp_sym(b, 'tls') == 'implicit'
	port := int(ftp_attr_int(b, 'port', if implicit { 990 } else { 21 }))
	root := ftp_attr(b, 'root')
	mode := if ftp_attr(b, 'requested-mode') != '' {
		ftp_sym(b, 'requested-mode')
	} else if ftp_attr(b, 'mode') != '' {
		ftp_sym(b, 'mode')
	} else {
		'passive'
	}
	key := '${host}\x00${port}\x00${root}\x00${ftp_attr(b, 'user')}\x00${ftp_attr(b, 'credential')}'
	{
		mut mu := ftp_mu()
		mu.lock()
		if id := g_ftp_keys[key] {
			if mut old := g_ftp_sessions[id] {
				if old.state == 'open' && old.has_est {
					est := old.est
					mu.unlock()
					return est
				}
				ftp_teardown(mut old)
				g_ftp_sessions.delete(id)
			}
			g_ftp_keys.delete(key)
		}
		mu.unlock()
	}
	// every §4.5-admitted candidate, dialled as net.md §4.4's Happy Eyeballs
	// does; the one that connects is pinned (cx-platform-net#4).
	cands, derr := net_ssrf_check_all(host, port)
	if e := derr {
		return e
	}
	timeout_ms := ftp_ms(opts, 'timeout', 30000)
	mut conn, pinned := net_dial_tcp_candidates(cands, port) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the control connection to ${host}:${port} cannot be established: ${err.msg()}')
	}
	conn.set_read_timeout(timeout_ms * time.millisecond)
	conn.set_write_timeout(timeout_ms * time.millisecond)
	peer := ftp_ip_of((conn.peer_addr() or { net.Addr{} }).str())
	mut s := &FtpSess{
		id:         ftp_next_id()
		key:        key
		host:       host
		port:       port
		root:       root
		peer:       if peer != '' { peer } else { pinned }
		mode:       mode
		state:      'connected'
		tls_name:   host
		tls_opts:   opts
		timeout_ms: timeout_ms
		conn:       conn
		est:        cx.mk_null()
	}
	if implicit {
		s.ssl = ftp_tls_client(s, mut conn) or {
			conn.close() or {}
			return mk_err(code.net_err_tls_handshake, 'E_NET_TLS_HANDSHAKE_FAILED: ${host}:${port}: ${err.msg()}')
		}
	}
	mut mu := ftp_mu()
	mu.lock()
	g_ftp_sessions[s.id] = s
	g_ftp_keys[key] = s.id
	mu.unlock()
	return ftp_session_el(s)
}

fn ftp_raw_read(mut s FtpSess, mut buf []u8) !int {
	if !isnil(s.ssl) {
		return s.ssl.read(mut buf)!
	}
	return s.conn.read(mut buf)!
}

fn ftp_raw_write(mut s FtpSess, data []u8) ! {
	if !isnil(s.ssl) {
		s.ssl.write(data)!
		return
	}
	s.conn.write(data)!
}

// ftp_read_line — one CRLF (or LF) terminated line off the control channel,
// buffered; the terminator is kept so the CX half reads the reply verbatim.
fn ftp_read_line(mut s FtpSess) !string {
	for {
		i := s.rbuf.index(`\n`)
		if i >= 0 {
			line := s.rbuf[..i + 1].bytestr()
			s.rbuf = s.rbuf[i + 1..].clone()
			return line
		}
		if s.rbuf.len > ftp_line_max_octets {
			return error('a reply line over ${ftp_line_max_octets} octets')
		}
		mut buf := []u8{len: 4096}
		n := ftp_raw_read(mut s, mut buf)!
		if n <= 0 {
			return error('closed')
		}
		s.rbuf << buf[..n]
	}
	return error('unreachable')
}

// ftp-exchange (session line) — write `line` CRLF (nothing for ""), then
// frame ONE reply: a single line, or the multiline form up to the line
// carrying the same code and a space. Answers [raw text=] with the octets
// as they came; the CX half's read-reply judges them.
fn ftp_exchange(args []cx.Node) cx.Node {
	if e := ftp_need(args, 2, 'exchange') {
		return e
	}
	mut s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	line := ftp_scalar_str(args[1])
	if line.contains('\r') || line.contains('\n') || line.contains('\x00') {
		return mk_err(ftp_code_name, 'E_FTP_NAME_INVALID: a command line carrying CR, LF or NUL is a second command and is refused')
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if s.state == 'closed' || s.state == 'lost' {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the session is ${s.state}')
	}
	if line != '' {
		ftp_raw_write(mut s, '${line}\r\n'.bytes()) or {
			return ftp_lost(mut s, 'failed on write (${err.msg()})')
		}
	}
	return ftp_read_reply(mut s)
}

fn ftp_read_reply(mut s FtpSess) cx.Node {
	mut out := []string{}
	first := ftp_read_line(mut s) or {
		if net_err_is_timeout(err) {
			return ftp_lost(mut s, 'answered nothing within ${s.timeout_ms} ms')
		}
		return ftp_lost(mut s, 'closed mid-operation (${err.msg()})')
	}
	out << first
	if first.len >= 4 && first[3] == `-` {
		close := first[..3] + ' '
		for {
			if out.len >= ftp_reply_max_lines {
				return mk_err(ftp_code_protocol, 'E_FTP_PROTOCOL: a multiline reply over ${ftp_reply_max_lines} lines whose closing line never arrived')
			}
			l := ftp_read_line(mut s) or {
				return ftp_lost(mut s, 'closed inside a multiline reply (${err.msg()})')
			}
			out << l
			if l.starts_with(close) {
				break
			}
		}
	}
	return ftp_el('raw', [ftp_a('text', out.join(''))], [])
}

// ftp-starttls (session) — the AUTH TLS upgrade after the peer's 234. Octets
// already buffered past the 234 arrived BEFORE the handshake, in the clear,
// and would be read as if protected: that is the STARTTLS injection class,
// refused CXER6801 rather than carried.
fn ftp_starttls(args []cx.Node) cx.Node {
	if e := ftp_need(args, 1, 'starttls') {
		return e
	}
	mut s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if s.rbuf.len > 0 {
		ftp_teardown(mut s)
		return mk_err(ftp_code_tls, 'E_FTP_TLS: ${s.rbuf.len} octets arrived after the 234 and before the TLS handshake — refused, never read as protected')
	}
	mut conn := s.conn
	s.ssl = ftp_tls_client(s, mut conn) or {
		ftp_teardown(mut s)
		return mk_err(code.net_err_tls_handshake, 'E_NET_TLS_HANDSHAKE_FAILED: ${s.host}:${s.port}: ${err.msg()}')
	}
	return ftp_session_el(s)
}

// ftp-login (session user credential anonymous) — USER, then PASS where the
// peer asks for one (331), inside the protected channel. The password is
// consumed here and written here; the answer is the last reply, raw.
fn ftp_login(args []cx.Node) cx.Node {
	if e := ftp_need(args, 4, 'login') {
		return e
	}
	mut s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	anonymous := ftp_scalar_str(args[3]) == 'true'
	user := if anonymous { 'anonymous' } else { ftp_scalar_str(args[1]) }
	mut pass := 'anonymous@'
	if !anonymous {
		cred := if inner := secret_consume(args[2]) { inner } else { args[2] }
		pass = ftp_scalar_str(cred)
	}
	if user.contains_any('\r\n\x00') || pass.contains_any('\r\n\x00') {
		return mk_err(ftp_code_name, 'E_FTP_NAME_INVALID: a user or credential carrying CR, LF or NUL is a second command and is refused')
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	ftp_raw_write(mut s, 'USER ${user}\r\n'.bytes()) or {
		return ftp_lost(mut s, 'failed on write (${err.msg()})')
	}
	r1 := ftp_read_reply(mut s)
	if !r1.is_element() || r1.element().name != 'raw' {
		return r1
	}
	if !ftp_attr(r1, 'text').starts_with('331') {
		return r1
	}
	ftp_raw_write(mut s, 'PASS ${pass}\r\n'.bytes()) or {
		return ftp_lost(mut s, 'failed on write (${err.msg()})')
	}
	return ftp_read_reply(mut s)
}

// ftp-established (session element) — the CX half's session element, stored
// so an `open` of the same binding answers it again.
fn ftp_established(args []cx.Node) cx.Node {
	if e := ftp_need(args, 2, 'established') {
		return e
	}
	mut s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	s.mu.lock()
	s.est = args[1]
	s.has_est = true
	s.state = 'open'
	s.mu.unlock()
	return args[1]
}

fn ftp_teardown(mut s FtpSess) {
	if !isnil(s.ssl) {
		s.ssl.close_notify()
		s.ssl.shutdown() or {}
		s.ssl = unsafe { nil }
	}
	if !isnil(s.conn) {
		s.conn.close() or {}
		s.conn = unsafe { nil }
	}
	s.state = 'closed'
}

// ftp-close (session) — idempotent.
fn ftp_close(args []cx.Node) cx.Node {
	if args.len < 1 {
		return cx.mk_null()
	}
	mut s := ftp_lookup(args[0]) or { return cx.mk_null() }
	s.mu.lock()
	ftp_teardown(mut s)
	s.mu.unlock()
	mut mu := ftp_mu()
	mu.lock()
	g_ftp_sessions.delete(s.id)
	if g_ftp_keys[s.key] or { 0 } == s.id {
		g_ftp_keys.delete(s.key)
	}
	mu.unlock()
	return cx.mk_null()
}

// ── the data connection ──────────────────────────────────────────────

fn ftp_data_register(mut d FtpData) {
	d.id = ftp_next_id()
	mut mu := ftp_mu()
	mu.lock()
	g_ftp_data[d.id] = d
	mu.unlock()
}

// ftp-data-dial (session host port) — the passive data connection, dialed at
// the endpoint the CX half's check-data-endpoint answered, over net's §4.5
// guard: the second dial is a dial like any other.
fn ftp_data_dial(args []cx.Node) cx.Node {
	if e := ftp_need(args, 3, 'data-dial') {
		return e
	}
	s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	host := ftp_scalar_str(args[1])
	port := int(ftp_scalar_str(args[2]).i64())
	cands, derr := net_ssrf_check_all(host, port)
	if e := derr {
		return e
	}
	mut conn, _ := net_dial_tcp_candidates(cands, port) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the data connection to ${host}:${port} cannot be established: ${err.msg()}')
	}
	conn.set_read_timeout(s.timeout_ms * time.millisecond)
	conn.set_write_timeout(s.timeout_ms * time.millisecond)
	mut d := &FtpData{
		sess: s.id
		peer: host
		host: host
		port: port
		conn: conn
	}
	ftp_data_register(mut d)
	return ftp_data_el(d)
}

// ftp-data-listen (session) — active mode's listener, on the control
// connection's own local address and a port the kernel picks.
fn ftp_data_listen(args []cx.Node) cx.Node {
	if e := ftp_need(args, 1, 'data-listen') {
		return e
	}
	s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	if isnil(s.conn) {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the session is closed')
	}
	local := ftp_ip_of((s.conn.addr() or { net.Addr{} }).str())
	mut l := net.listen_tcp(if local.contains(':') { .ip6 } else { .ip }, net_join_host_port(local,
		0)) or {
		return mk_err(ftp_code_mode, 'E_FTP_MODE: active mode cannot listen on ${local}: ${err.msg()}')
	}
	l.set_accept_timeout(s.timeout_ms * time.millisecond)
	port := (l.addr() or { net.Addr{} }).port() or { u16(0) }
	mut d := &FtpData{
		sess:     s.id
		host:     local
		port:     int(port)
		listener: l
	}
	ftp_data_register(mut d)
	return ftp_data_el(d)
}

// ftp-data-accept (data) — active mode's one connection; the answer names
// the address it came from, which the CX half holds to the control
// connection's peer.
fn ftp_data_accept(args []cx.Node) cx.Node {
	if e := ftp_need(args, 1, 'data-accept') {
		return e
	}
	mut d := ftp_data_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no data connection')
	}
	if isnil(d.listener) {
		return ftp_data_el(d)
	}
	s := g_ftp_sessions[d.sess] or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the session is closed')
	}
	mut conn := net_tcp_accept(mut d.listener) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the peer never opened the active data connection: ${err.msg()}')
	}
	d.listener.close() or {}
	d.listener = unsafe { nil }
	conn.set_read_timeout(s.timeout_ms * time.millisecond)
	conn.set_write_timeout(s.timeout_ms * time.millisecond)
	d.conn = conn
	d.peer = ftp_ip_of((conn.peer_addr() or { net.Addr{} }).str())
	return ftp_data_el(d)
}

// ftp-data-secure (session data) — the data channel's own TLS handshake,
// after the transfer command's 1xx (PROT P was accepted at open).
fn ftp_data_secure(args []cx.Node) cx.Node {
	if e := ftp_need(args, 2, 'data-secure') {
		return e
	}
	s := ftp_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no open session')
	}
	mut d := ftp_data_lookup(args[1]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no data connection')
	}
	if isnil(d.conn) {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the data connection is not open')
	}
	mut conn := d.conn
	d.ssl = ftp_data_tls_client(s, mut conn) or {
		return mk_err(ftp_code_tls, 'E_FTP_TLS: the data channel did not complete its TLS handshake — a data channel is protected or it carries nothing (${err.msg()})')
	}
	return ftp_data_el(d)
}

struct FtpLimits {
	max_bytes     i64
	max_seconds   i64
	stall_seconds i64
}

fn ftp_limits(n cx.Node) FtpLimits {
	return FtpLimits{
		max_bytes:     ftp_attr_int(n, 'max-bytes', 4294967296)
		max_seconds:   ftp_attr_int(n, 'max-seconds', 3600)
		stall_seconds: ftp_attr_int(n, 'stall-seconds', 60)
	}
}

fn ftp_chunk(moved i64, started time.Time, progressed time.Time, reason string, data []u8, with_data bool) cx.Node {
	mut items := []cx.Node{}
	if with_data {
		items << ftp_el('data', [], [code.bytes_node(data)])
	}
	return ftp_el('chunk', [
		ftp_a_int('bytes', moved),
		ftp_a('started', ftp_instant(started)),
		ftp_a('progressed', ftp_instant(progressed)),
		ftp_a('ended', ftp_instant(time.now())),
		ftp_a_atom('reason', reason),
		ftp_a('address', ftp_address(data)),
	], items)
}

fn ftp_data_raw_read(mut d FtpData, mut buf []u8) !int {
	if !isnil(d.ssl) {
		return d.ssl.read(mut buf)!
	}
	return d.conn.read(mut buf)!
}

// ftp-data-read (data limits) — the octets until the peer closes the data
// connection (`reason=:eof` — on FTP the close IS the end of the file), and
// STOPS, deciding nothing, at the first limit: one octet past max-bytes
// (`:bytes`, measured on what was SEEN), max-seconds elapsed (`:seconds`),
// or no octet for stall-seconds (`:stall`). A reset is `:lost`.
fn ftp_data_read(args []cx.Node) cx.Node {
	if e := ftp_need(args, 2, 'data-read') {
		return e
	}
	mut d := ftp_data_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no data connection')
	}
	lim := ftp_limits(args[1])
	stall := lim.stall_seconds * time.second
	if !isnil(d.ssl) {
		d.ssl.set_read_timeout(stall)
	} else if !isnil(d.conn) {
		d.conn.set_read_timeout(stall)
	} else {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: the data connection is not open')
	}
	started := time.now()
	mut progressed := started
	mut data := []u8{}
	mut buf := []u8{len: 32768}
	mut reason := 'eof'
	for {
		if time.since(started).seconds() > f64(lim.max_seconds) {
			reason = 'seconds'
			break
		}
		n := ftp_data_raw_read(mut d, mut buf) or {
			if net_err_is_timeout(err) || err.msg().contains('did not receive any data') {
				reason = 'stall'
			} else if err is io.Eof {
				reason = 'eof'
			} else {
				reason = 'lost'
			}
			break
		}
		if n <= 0 {
			reason = 'eof'
			break
		}
		data << buf[..n]
		progressed = time.now()
		if i64(data.len) > lim.max_bytes {
			reason = 'bytes'
			break
		}
	}
	return ftp_chunk(i64(data.len), started, progressed, reason, data, true)
}

// ftp-data-write (data octets limits) — the octets, then the close that IS
// the end of the file on FTP: a TLS close_notify first (a peer under PROT P
// reads a missing one as a truncated transfer), then the socket.
fn ftp_data_write(args []cx.Node) cx.Node {
	if e := ftp_need(args, 3, 'data-write') {
		return e
	}
	mut d := ftp_data_lookup(args[0]) or {
		return mk_err(ftp_code_session, 'E_FTP_SESSION: no data connection')
	}
	payload := if args[1].is_scalar_node() { code.scalar_octets(args[1], args[1].scalar_node().value) } else { []u8{} }
	lim := ftp_limits(args[2])
	started := time.now()
	mut progressed := started
	mut sent := i64(0)
	mut reason := 'eof'
	chunk := 32768
	for sent < i64(payload.len) {
		if time.since(started).seconds() > f64(lim.max_seconds) {
			reason = 'seconds'
			break
		}
		end := if sent + chunk > payload.len { payload.len } else { int(sent) + chunk }
		part := payload[int(sent)..end]
		n := ftp_data_raw_write(mut d, part) or {
			reason = if net_err_is_timeout(err) { 'stall' } else { 'lost' }
			break
		}
		sent += n
		progressed = time.now()
	}
	ftp_data_teardown(mut d)
	return ftp_chunk(sent, started, progressed, reason, []u8{}, false)
}

fn ftp_data_teardown(mut d FtpData) {
	if !isnil(d.ssl) {
		d.ssl.close_notify()
		d.ssl.shutdown() or {}
		d.ssl = unsafe { nil }
	}
	if !isnil(d.conn) {
		d.conn.close() or {}
		d.conn = unsafe { nil }
	}
	if !isnil(d.listener) {
		d.listener.close() or {}
		d.listener = unsafe { nil }
	}
}

// ftp-data-close (data) — idempotent.
fn ftp_data_close(args []cx.Node) cx.Node {
	if args.len < 1 {
		return cx.mk_null()
	}
	mut d := ftp_data_lookup(args[0]) or { return cx.mk_null() }
	ftp_data_teardown(mut d)
	mut mu := ftp_mu()
	mu.lock()
	g_ftp_data.delete(d.id)
	mu.unlock()
	return cx.mk_null()
}

fn ftp_data_raw_write(mut d FtpData, part []u8) !int {
	if !isnil(d.ssl) {
		return d.ssl.write(part)!
	}
	return d.conn.write(part)!
}
