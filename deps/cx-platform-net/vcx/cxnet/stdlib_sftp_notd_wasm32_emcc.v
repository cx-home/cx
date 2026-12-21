@[has_globals]
module cxnet

import code {
	cap_guard,
	el_attr_str,
	mk_err,
	net_map_get,
	net_map_get_ms,
	net_dial_tcp_candidates,
	net_ssrf_check_all,
	secret_consume,
}
import cx
import net
import net.ssh2
import sync
import time
import crypto.sha256

// stdlib_sftp_notd_wasm32_emcc.v — the octets beneath cx-platform/sftp
// (spec/03-approved/platform/sftp.md; cx-private #1457, RULED: 1430-c, SSHL-1).
//
// THE SPLIT (sftp.md §3.1, S-5). Every DECISION the module makes — where a
// path resolves, whether a link escapes, whether a host key is the bound one,
// which class a status is, what a resume plan is, whether an observation is
// inside a bound — is a pure def in stdlib/sftp.cx, graded by the hermetic
// corpus with no peer. What is here decides nothing: it dials, runs the SSH
// transport through the fork's `net.ssh2` (libssh2 over mbedTLS), and answers
// what the peer said as DATA — the presented host key, a directory's raw
// names and attributes, a status the peer answered, the octets a read carried
// and when they arrived — for the CX half to judge. So `open` is two calls
// here with the verification between them in CX: `sftp-connect` stops after
// the key exchange, and `sftp-auth` is reached only if the presented key is
// the bound one (S-1: the host key is verified before the credential is
// resolved).
//
// CAPABILITY. Every builtin below charges `net` at its own effect point,
// FIRST, before any argument is read (security.md §2.1; sftp.md §8), so the
// conformance corpus's empty grant sees CXER0271 for every verb. `connect`
// then runs net's §4.5 guard (resolve, the deny set, the scoped grant) and
// dials the address it pinned.
//
// ERRORS. The session codes are the module's band: CXER6700 (the session
// could not be established or was lost), CXER6703 (authentication refused),
// CXER6704 (the peer speaks nothing this client reads). A failure the peer
// answered with an SFTP STATUS is not raised here at all: it comes back as
// `[status code= verb= message=]` for `classify` to place (§3.4).
//
// WASM. This file is excluded from the wasm32 build by its suffix; its twin
// `stdlib_sftp_d_wasm32_emcc.v` answers every verb with the capability check
// and then CXER6700, so the wasm linker sees no libssh2 symbol (SSHL-1).

const sftp_code_session = 'cx-err:CXER6700'
const sftp_code_auth = 'cx-err:CXER6703'
const sftp_code_protocol = 'cx-err:CXER6704'
const sftp_code_unbound = 'cx-err:CXER6309'

@[heap]
struct SftpSess {
mut:
	id          int
	key         string
	host        string
	port        int
	root        string
	user        string
	state       string // connected | open | lost | closed
	algorithm   string
	fingerprint string
	sess        &ssh2.Session = unsafe { nil }
	conn        &net.TcpConn  = unsafe { nil }
	mu          &sync.Mutex   = sync.new_mutex()
}

__global g_sftp_sessions = map[int]&SftpSess{}
__global g_sftp_next = int(1)
__global g_sftp_mu = &sync.Mutex(unsafe { nil })

fn sftp_mu() &sync.Mutex {
	if isnil(g_sftp_mu) {
		g_sftp_mu = sync.new_mutex()
	}
	return g_sftp_mu
}

fn sftp_attr(n cx.Node, name string) string {
	if !n.is_element() {
		return ''
	}
	return el_attr_str(*n.element(), name)
}

fn sftp_attr_int(n cx.Node, name string, dflt i64) i64 {
	s := sftp_attr(n, name)
	if s == '' {
		return dflt
	}
	return s.i64()
}

fn sftp_opt_str(opts cx.Node, key string) string {
	v := net_map_get(opts, key) or { return '' }
	if inner := secret_consume(v) {
		return sftp_scalar_str(inner)
	}
	return sftp_scalar_str(v)
}

fn sftp_scalar_str(v cx.Node) string {
	if v.is_scalar_node() {
		return cx.scalar_value_str_public(v.scalar_node().value)
	}
	return ''
}

fn sftp_a(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(v)
	}
}

fn sftp_a_int(name string, v i64) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_of(v)
		has_dtype: true
		dtype:     .int_type
	}
}

fn sftp_a_atom(name string, v string) cx.Attribute {
	return cx.Attribute{
		name:      name
		value:     cx.sv_string(v)
		has_dtype: true
		dtype:     .atom_type
	}
}

fn sftp_el(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

fn sftp_instant(t time.Time) string {
	u := t.as_utc()
	return '${u.year:04}-${u.month:02}-${u.day:02}T${u.hour:02}:${u.minute:02}:${u.second:02}Z'
}

fn sftp_instant_unix(s u64) string {
	return sftp_instant(time.unix(i64(s)))
}

fn sftp_address(b []u8) string {
	return 'sha2-256:' + sha256.sum(b).hex()
}

fn sftp_session_el(s &SftpSess) cx.Node {
	return sftp_el('sftp-session', [
		sftp_a_int('id', s.id),
		sftp_a('host', s.host),
		sftp_a_int('port', s.port),
		sftp_a('root', s.root),
		sftp_a_atom('state', s.state),
	], [
		sftp_el('host-key', [sftp_a('algorithm', s.algorithm),
			sftp_a('fingerprint', s.fingerprint)], []),
	])
}

fn sftp_lookup(n cx.Node) ?&SftpSess {
	id := int(sftp_attr_int(n, 'id', 0))
	if id == 0 {
		return none
	}
	mut mu := sftp_mu()
	mu.lock()
	defer {
		mu.unlock()
	}
	return g_sftp_sessions[id] or { return none }
}

// sftp_resource names the effect point's resource for the capability check:
// the session's (or the binding's) host and port.
fn sftp_resource(name string, args []cx.Node) string {
	if args.len > 0 && args[0].is_element() {
		h := sftp_attr(args[0], 'host')
		if h != '' {
			return '${h}:${sftp_attr_int(args[0], 'port', 22)}'
		}
	}
	return name
}

// sftp_status answers a peer's refusal as data for `classify`.
fn sftp_status(e IError, verb string) cx.Node {
	if e is ssh2.Ssh2Error {
		if e.code == ssh2.error_sftp_protocol {
			return sftp_el('status', [sftp_a_int('code', i64(e.status)),
				sftp_a('verb', verb), sftp_a('message', e.detail)], [])
		}
	}
	// the session itself failed — SSH_FX_CONNECTION_LOST's meaning: the
	// operation did not happen, and the session is gone
	return sftp_el('status', [sftp_a_int('code', 7), sftp_a('verb', verb),
		sftp_a('message', 'connection lost')], [])
}

fn sftp_is_session_failure(e IError) bool {
	if e is ssh2.Ssh2Error {
		return e.code != ssh2.error_sftp_protocol
	}
	return true
}

fn sftp_mark_lost(mut s SftpSess) {
	s.state = 'lost'
}

pub fn sftp_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('sftp-') {
		return none
	}
	if name !in sftp_gated_prims {
		return none
	}
	// ── the capability, first (security.md §2.1, sftp.md §8) ────────────
	if d := cap_guard('net', sftp_resource(name, args)) {
		return d
	}
	return match name {
		'sftp-connect' { sftp_connect(args) }
		'sftp-auth' { sftp_auth(args) }
		'sftp-close' { sftp_close(args) }
		'sftp-list' { sftp_list(args) }
		'sftp-stat' { sftp_stat(args) }
		'sftp-get' { sftp_get(args) }
		'sftp-put' { sftp_put(args) }
		'sftp-rename' { sftp_rename(args) }
		'sftp-remove' { sftp_remove(args) }
		'sftp-mkdir' { sftp_mkdir(args) }
		'sftp-test-server' { sftp_test_server_builtin(args) }
		'sftp-test-server-stop' { sftp_test_server_stop_builtin(args) }
		'sftp-test-server-file' { sftp_test_server_file_builtin(args) }
		else { none }
	}
}

fn sftp_need(args []cx.Node, n int, what string) ?cx.Node {
	if args.len < n {
		return mk_err(sftp_code_protocol, 'E_SFTP_PROTOCOL: ${what} expects ${n} arguments')
	}
	return none
}

// ── sftp-connect (binding opts) — dial, and the key exchange ─────────────
//
// Stops after the transport's key exchange: authenticates nothing, and
// answers the key the peer presented for `open` to verify against the bound
// known-hosts BEFORE anything is authenticated. `opts.host-key-algorithms`
// narrows the host-key algorithms offered to the ones the bound rows pin, so
// a peer holding several keys presents the one the deployment pinned.
// Idempotent per binding: a live session for the same host, port, root, user
// and credential handle is answered again.
fn sftp_connect(args []cx.Node) cx.Node {
	if e := sftp_need(args, 1, 'connect') {
		return e
	}
	b := args[0]
	opts := if args.len > 1 { args[1] } else { cx.mk_empty_map() }
	host := sftp_attr(b, 'host')
	port := int(sftp_attr_int(b, 'port', 22))
	root := sftp_attr(b, 'root')
	user := sftp_attr(b, 'user')
	key := '${host}|${port}|${root}|${user}|${sftp_attr(b, 'credential')}'
	mut mu := sftp_mu()
	mu.lock()
	for _, s in g_sftp_sessions {
		if s.key == key && s.state == 'open' {
			el := sftp_session_el(s)
			mu.unlock()
			return el
		}
	}
	mu.unlock()
	// every §4.5-admitted candidate, dialled as net.md §4.4's Happy Eyeballs
	// does; the one that connects is pinned (cx-platform-net#4).
	cands, derr := net_ssrf_check_all(host, port)
	if e := derr {
		return e
	}
	timeout := net_map_get_ms(opts, 'timeout') or { i64(30000) }
	mut conn, _ := net_dial_tcp_candidates(cands, port) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: connect ${host}:${port}: ${err.msg()}')
	}
	mut sess := ssh2.new_session(int(timeout)) or {
		conn.close() or {}
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	algs := sftp_opt_str(opts, 'host-key-algorithms')
	if algs != '' {
		sess.prefer(ssh2.method_hostkey, algs) or {
			sess.close()
			conn.close() or {}
			return mk_err(sftp_code_protocol,
				'E_SFTP_PROTOCOL: no host-key algorithm this client reads among ${algs}')
		}
	}
	sess.handshake(conn.sock.handle) or {
		ecode := if err.code() == -5 { sftp_code_protocol } else { sftp_code_session }
		sess.close()
		conn.close() or {}
		return mk_err(ecode,
			'E_SFTP_SESSION: the key exchange with ${host}:${port} failed: ${err.msg()}')
	}
	alg, _ := sess.host_key() or {
		sess.close()
		conn.close() or {}
		return mk_err(sftp_code_protocol, 'E_SFTP_PROTOCOL: no host key was negotiated')
	}
	digest := sess.host_key_sha256() or {
		sess.close()
		conn.close() or {}
		return mk_err(sftp_code_protocol, 'E_SFTP_PROTOCOL: no host key digest')
	}
	mut s := &SftpSess{
		key:         key
		host:        host
		port:        port
		root:        root
		user:        user
		state:       'connected'
		algorithm:   alg
		fingerprint: 'sha2-256:' + digest.hex()
		sess:        sess
		conn:        conn
	}
	mu.lock()
	s.id = g_sftp_next
	g_sftp_next++
	g_sftp_sessions[s.id] = s
	mu.unlock()
	return sftp_session_el(s)
}

// ── sftp-auth (session binding opts) — authenticate, then the subsystem ──
//
// Reached only after `open` verified the presented key. The credential is
// the VALUE the caller resolved from the binding's handle (`opts.credential`,
// a string or a `[?secret]`, consumed here — the effect point); the binding
// names the scheme and the user and never a value.
fn sftp_auth(args []cx.Node) cx.Node {
	if e := sftp_need(args, 2, 'auth') {
		return e
	}
	mut s := sftp_lookup(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: no live session for this handle')
	}
	if s.state == 'open' {
		return sftp_session_el(s)
	}
	if s.state != 'connected' {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: the session is ${s.state}')
	}
	b := args[1]
	opts := if args.len > 2 { args[2] } else { cx.mk_empty_map() }
	scheme := sftp_attr(b, 'auth').trim_left(':')
	secret := sftp_opt_str(opts, 'credential')
	if secret == '' {
		return mk_err(sftp_code_unbound,
			'E_CONNECTOR_CREDENTIAL_UNBOUND: auth=${scheme} names a handle and no value was resolved for it — a session with no credential is refused at open (connector.md §4.2)')
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	match scheme {
		'password' {
			s.sess.auth_password(s.user, secret) or { return sftp_auth_err(mut s, err) }
		}
		'public-key' {
			s.sess.auth_public_key(s.user, secret, sftp_opt_str(opts, 'passphrase')) or {
				return sftp_auth_err(mut s, err)
			}
		}
		else {
			return mk_err(sftp_code_auth,
				'E_SFTP_AUTH: auth=${scheme} is not a scheme this module carries (public-key, password)')
		}
	}

	s.sess.sftp_start() or {
		sftp_mark_lost(mut s)
		return mk_err(sftp_code_protocol,
			'E_SFTP_PROTOCOL: the peer did not start the sftp subsystem: ${err.msg()}')
	}
	s.state = 'open'
	return sftp_session_el(s)
}

fn sftp_auth_err(mut s SftpSess, e IError) cx.Node {
	c := e.code()
	if c == ssh2.error_authentication_failed || c == ssh2.error_publickey_unverified {
		return mk_err(sftp_code_auth,
			'E_SFTP_AUTH: ${s.host}:${s.port} refused the bound credential for ${s.user}')
	}
	if c == -16 {
		return mk_err(sftp_code_auth,
			'E_SFTP_AUTH: the bound private key is not one this client reads (PEM: PKCS#1/PKCS#8 RSA, SEC1/PKCS#8 ECDSA)')
	}
	sftp_mark_lost(mut s)
	return mk_err(sftp_code_session,
		'E_SFTP_SESSION: authentication with ${s.host}:${s.port} failed: ${e.msg()}')
}

// ── sftp-close (session) — idempotent ─────────────────────────────────────
fn sftp_close(args []cx.Node) cx.Node {
	if args.len < 1 {
		return cx.mk_null()
	}
	id := int(sftp_attr_int(args[0], 'id', 0))
	mut mu := sftp_mu()
	mu.lock()
	mut s := g_sftp_sessions[id] or {
		mu.unlock()
		return cx.mk_null()
	}
	g_sftp_sessions.delete(id)
	mu.unlock()
	s.mu.lock()
	if !isnil(s.sess) {
		s.sess.close()
	}
	if !isnil(s.conn) {
		s.conn.close() or {}
	}
	s.state = 'closed'
	s.mu.unlock()
	return cx.mk_null()
}

fn sftp_open_session(n cx.Node) !&SftpSess {
	s := sftp_lookup(n) or { return error('no live session for this handle') }
	if s.state != 'open' {
		return error('the session is ${s.state}')
	}
	return s
}

fn sftp_kind(a ssh2.Attrs) string {
	if a.is_dir() {
		return 'directory'
	}
	if a.is_link() {
		return 'symlink'
	}
	if a.is_regular() {
		return 'regular'
	}
	return 'other'
}

fn sftp_attrs_el(name string, a ssh2.Attrs, target string) cx.Node {
	mut attrs := []cx.Attribute{}
	if name != '' {
		attrs << sftp_a('name', name)
	}
	attrs << sftp_a_atom('type', sftp_kind(a))
	if a.has_size && !a.is_dir() && !a.is_link() {
		attrs << sftp_a_int('size', i64(a.size))
	}
	if a.has_mtime {
		attrs << sftp_a('mtime', sftp_instant_unix(a.mtime))
	}
	if target != '' {
		attrs << sftp_a('target', target)
	}
	return sftp_el('attrs', attrs, [])
}

// ── sftp-list (session path limit) — a directory's raw names ─────────────
//
// Reads at most `limit` members (the caller asks for one past its bound, so
// a directory over the bound costs limit reads and is still visibly over
// it), and answers each link's target as the peer states it (READLINK) for
// `read-listing` to resolve against the root.
fn sftp_list(args []cx.Node) cx.Node {
	if e := sftp_need(args, 3, 'list') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	path := sftp_scalar_str(args[1])
	limit := int(sftp_scalar_str(args[2]).i64())
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	entries, _ := s.sess.read_dir(path, limit) or {
		if sftp_is_session_failure(err) {
			sftp_mark_lost(mut s)
		}
		return sftp_status(err, 'list')
	}
	mut items := []cx.Node{}
	for e in entries {
		mut target := ''
		if e.attrs.is_link() {
			target = s.sess.read_link(path.trim_right('/') + '/' + e.name) or { '' }
		}
		items << sftp_attrs_el(e.name, e.attrs, target)
	}
	return sftp_el('names', [sftp_a('path', path)], items)
}

// ── sftp-stat (session path) — LSTAT, never STAT (§3.3) ──────────────────
fn sftp_stat(args []cx.Node) cx.Node {
	if e := sftp_need(args, 2, 'stat') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	path := sftp_scalar_str(args[1])
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	a := s.sess.lstat(path) or {
		if sftp_is_session_failure(err) {
			sftp_mark_lost(mut s)
		}
		return sftp_status(err, 'stat')
	}
	mut target := ''
	if a.is_link() {
		target = s.sess.read_link(path) or { '' }
	}
	return sftp_attrs_el('', a, target)
}

struct SftpLimits {
	max_bytes     i64
	max_seconds   i64
	stall_seconds i64
}

fn sftp_limits(n cx.Node) SftpLimits {
	return SftpLimits{
		max_bytes:     sftp_attr_int(n, 'max-bytes', 4294967296)
		max_seconds:   sftp_attr_int(n, 'max-seconds', 3600)
		stall_seconds: sftp_attr_int(n, 'stall-seconds', 60)
	}
}

fn sftp_chunk(offset i64, moved i64, started time.Time, progressed time.Time, ended string, data []u8, with_data bool) cx.Node {
	mut items := []cx.Node{}
	if with_data {
		items << sftp_el('data', [], [code.bytes_node(data)])
	}
	return sftp_el('chunk', [
		sftp_a_int('offset', offset),
		sftp_a_int('bytes', moved),
		sftp_a('started', sftp_instant(started)),
		sftp_a('progressed', sftp_instant(progressed)),
		sftp_a('ended', sftp_instant(time.now())),
		sftp_a_atom('reason', ended),
		sftp_a('address', sftp_address(data)),
	], items)
}

// ── sftp-get (session path offset length limits) — read octets ───────────
//
// Reads from `offset` until `length` octets have arrived or the file ends,
// and STOPS — deciding nothing — at the first of the limits the caller
// passed: one octet past max-bytes (`reason=:bytes`, the bound measured on
// what was SEEN), max-seconds elapsed (`:seconds`), or no octet for
// stall-seconds (`:stall`, libssh2's own per-operation timeout set to the
// stall floor). A session lost mid-read answers `:lost` with every octet
// that arrived before the cut, which is what a resume starts from.
fn sftp_get(args []cx.Node) cx.Node {
	if e := sftp_need(args, 5, 'get') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	path := sftp_scalar_str(args[1])
	offset := sftp_scalar_str(args[2]).i64()
	length := sftp_scalar_str(args[3]).i64()
	lim := sftp_limits(args[4])
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	mut f := s.sess.open_file(path, ssh2.fxf_read, 0) or {
		if sftp_is_session_failure(err) {
			sftp_mark_lost(mut s)
		}
		return sftp_status(err, 'get')
	}
	if offset > 0 {
		f.seek(u64(offset))
	}
	s.sess.set_timeout(int(lim.stall_seconds * 1000))
	started := time.now()
	mut progressed := started
	mut data := []u8{}
	mut buf := []u8{len: 32768}
	mut reason := 'complete'
	for i64(data.len) < length {
		if time.since(started).seconds() > f64(lim.max_seconds) {
			reason = 'seconds'
			break
		}
		want := length - i64(data.len)
		if want < i64(buf.len) {
			buf = []u8{len: int(want)}
		}
		n := f.read(mut buf) or {
			if err.code() == ssh2.error_timeout {
				// a read left outstanding on the wire: the session cannot
				// carry another request, so the next open dials afresh
				reason = 'stall'
				sftp_mark_lost(mut s)
			} else if sftp_is_session_failure(err) {
				reason = 'lost'
				sftp_mark_lost(mut s)
			} else {
				f.close() or {}
				s.sess.set_timeout(30000)
				return sftp_status(err, 'get')
			}
			break
		}
		if n == 0 {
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
	if s.state == 'open' {
		f.close() or {}
		s.sess.set_timeout(30000)
	}
	return sftp_chunk(offset, i64(data.len), started, progressed, reason, data, true)
}

// ── sftp-put (session path offset data limits) — write octets ─────────────
//
// Offset 0 opens with CREATE|EXCL, so the peer refuses an existing path
// (`:exists` — `put` never overwrites implicitly, file_surface.md F-7); a
// resume opens the existing file without truncation and writes from the
// offset the plan computed. The same limits as `get`, measured the same way.
fn sftp_put(args []cx.Node) cx.Node {
	if e := sftp_need(args, 5, 'put') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	path := sftp_scalar_str(args[1])
	offset := sftp_scalar_str(args[2]).i64()
	mut src := []u8{}
	if args[3].is_scalar_node() {
		src = code.scalar_octets(args[3], args[3].scalar_node().value)
	}
	lim := sftp_limits(args[4])
	flags := if offset == 0 {
		ssh2.fxf_write | ssh2.fxf_creat | ssh2.fxf_excl
	} else {
		ssh2.fxf_write
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	mut f := s.sess.open_file(path, flags, 0o644) or {
		if sftp_is_session_failure(err) {
			sftp_mark_lost(mut s)
		}
		return sftp_status(err, 'put')
	}
	if offset > 0 {
		f.seek(u64(offset))
	}
	s.sess.set_timeout(int(lim.stall_seconds * 1000))
	started := time.now()
	mut progressed := started
	mut sent := 0
	mut reason := 'complete'
	for sent < src.len {
		if time.since(started).seconds() > f64(lim.max_seconds) {
			reason = 'seconds'
			break
		}
		end := if sent + 32768 < src.len { sent + 32768 } else { src.len }
		f.write(src[sent..end]) or {
			if err.code() == ssh2.error_timeout {
				// a read left outstanding on the wire: the session cannot
				// carry another request, so the next open dials afresh
				reason = 'stall'
				sftp_mark_lost(mut s)
			} else if sftp_is_session_failure(err) {
				reason = 'lost'
				sftp_mark_lost(mut s)
			} else {
				f.close() or {}
				s.sess.set_timeout(30000)
				return sftp_status(err, 'put')
			}
			break
		}
		sent = end
		progressed = time.now()
	}
	if s.state == 'open' {
		f.close() or {
			s.sess.set_timeout(30000)
			return sftp_status(err, 'put')
		}
		s.sess.set_timeout(30000)
	}
	return sftp_chunk(offset, i64(sent), started, progressed, reason, src[..sent], false)
}

fn sftp_done() cx.Node {
	return sftp_el('done', [], [])
}

fn sftp_rename(args []cx.Node) cx.Node {
	if e := sftp_need(args, 3, 'rename') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.sess.rename(sftp_scalar_str(args[1]), sftp_scalar_str(args[2])) or {
		if sftp_is_session_failure(err) {
			sftp_mark_lost(mut s)
		}
		return sftp_status(err, 'rename')
	}
	return sftp_done()
}

// sftp-remove (session path kind) — REMOVE for a file, RMDIR for a directory;
// the kind is `stat`'s answer, read by the CX half (§3.3).
fn sftp_remove(args []cx.Node) cx.Node {
	if e := sftp_need(args, 3, 'remove') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	path := sftp_scalar_str(args[1])
	is_dir := sftp_scalar_str(args[2]).trim_left(':') == 'dir'
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if is_dir {
		s.sess.remove_dir(path) or {
			if sftp_is_session_failure(err) {
				sftp_mark_lost(mut s)
			}
			return sftp_status(err, 'delete')
		}
	} else {
		s.sess.remove_file(path) or {
			if sftp_is_session_failure(err) {
				sftp_mark_lost(mut s)
			}
			return sftp_status(err, 'delete')
		}
	}
	return sftp_done()
}

fn sftp_mkdir(args []cx.Node) cx.Node {
	if e := sftp_need(args, 2, 'mkdir') {
		return e
	}
	mut s := sftp_open_session(args[0]) or {
		return mk_err(sftp_code_session, 'E_SFTP_SESSION: ${err.msg()}')
	}
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	s.sess.make_dir(sftp_scalar_str(args[1]), 0o755) or {
		if sftp_is_session_failure(err) {
			sftp_mark_lost(mut s)
		}
		return sftp_status(err, 'mkdir')
	}
	return sftp_done()
}

// ── the in-process test server's CX face ─────────────────────────────────

fn sftp_parse_instant(s string) i64 {
	if s == '' {
		return 0
	}
	t := time.parse_iso8601(s) or { return 0 }
	return t.unix()
}

// sftp-test-server (spec) — boot sftp_test_server_notd_wasm32_emcc.v's server
// on 127.0.0.1 over the tree `spec` declares:
//   [user name= password=]  [user name= key=true]
//   [dir path= mtime=]  [link path= target=]
//   [file path= mtime= stall-at= drop-at= status= 'content' | a bytes child]
fn sftp_test_server_builtin(args []cx.Node) cx.Node {
	if args.len < 1 || !args[0].is_element() {
		return mk_err(sftp_code_protocol,
			'E_SFTP_PROTOCOL: test-server expects its tree as an element')
	}
	spec := args[0].element()
	mut users := []SftpTestUserSpec{}
	mut nodes := map[string]SftpTestNodeSpec{}
	for it in spec.items {
		if !it.is_element() {
			continue
		}
		el := it.element()
		match el.name {
			'user' {
				users << SftpTestUserSpec{
					name:     el_attr_str(el, 'name')
					password: el_attr_str(el, 'password')
					key:      el_attr_str(el, 'key') == 'true'
				}
			}
			'dir', 'file', 'link' {
				mut data := []u8{}
				for c in el.items {
					if c.is_scalar_node() {
						data << code.scalar_octets(c, c.scalar_node().value)
					}
				}
				st := el_attr_str(el, 'stall-at')
				dr := el_attr_str(el, 'drop-at')
				stv := el_attr_str(el, 'status')
				nodes[el_attr_str(el, 'path')] = SftpTestNodeSpec{
					kind:     el.name
					data:     data
					target:   el_attr_str(el, 'target')
					mtime:    sftp_parse_instant(el_attr_str(el, 'mtime'))
					stall_at: if st == '' { i64(-1) } else { st.i64() }
					drop_at:  if dr == '' { i64(-1) } else { dr.i64() }
					status:   if stv == '' { u32(0) } else { u32(stv.int()) }
				}
			}
			else {}
		}
	}
	srv, keys := sftp_test_server_start(users, nodes) or {
		return mk_err(sftp_code_session,
			'E_SFTP_SESSION: the test server did not boot: ${err.msg()}')
	}
	mut items := []cx.Node{}
	for u in users {
		if pem := keys[u.name] {
			items << sftp_el('user', [sftp_a('name', u.name),
				sftp_a('private-key', pem)], [])
		}
	}
	return sftp_el('sftp-test-server', [
		sftp_a_int('id', srv.id),
		sftp_a('host', '127.0.0.1'),
		sftp_a_int('port', srv.port),
		sftp_a('algorithm', srv.algorithm),
		sftp_a('fingerprint', srv.fingerprint),
	], items)
}

fn sftp_test_server_stop_builtin(args []cx.Node) cx.Node {
	if args.len > 0 {
		sftp_test_server_stop(int(sftp_attr_int(args[0], 'id', 0)))
	}
	return cx.mk_null()
}

fn sftp_test_server_file_builtin(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(sftp_code_protocol, 'E_SFTP_PROTOCOL: test-server-file expects (server path)')
	}
	b := sftp_test_server_file(int(sftp_attr_int(args[0], 'id', 0)), sftp_scalar_str(args[1])) or {
		return cx.mk_element(cx.Element{
			name: '__cx_seq__'
		})
	}
	return code.bytes_node(b)
}
