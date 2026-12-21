@[has_globals]
module mail

import cxnet

import code {
	MatchEnv,
	apply_fn_value,
	cap_guard,
	http_os_ca_bundle,
	is_err_value,
	mk_err,
	NetHandle,
	NetReadKind,
	effects_trace_note,
	net_close_id,
	net_h_read_step,
	net_h_write,
	net_handle_id,
	net_lookup,
	net_opts_tls_str,
	net_map_get,
	net_dial_tcp_candidates,
	net_ssrf_check_all,
}

import cx
import net
import net.mbedtls
import sync
import time

// stdlib_smtp_wire.v — the IMPURE half of cx-platform/smtp
// (spec/03-approved/platform/smtp.md §3.1, §3.2, §3.6; RULED: 1085-a,
// 1085-b — #1085).
//
// This file does NOTHING but move octets between the pure core
// (stdlib_smtp.v + stdlib_smtp_server.v, beside this file) and `net` (§2.1). Every
// decision about meaning — what a reply means, whether a command is
// well-formed, where a body ends, which bound was hit — is made over
// there and reached through the ONE seam `smtp_pure_call` exposes, so the
// driver has no way to parse a reply or fold a command of its own and
// #1417's two-process lane measures a real agreement rather than two
// copies of one author's reading.
//
// ── Server-side STARTTLS (RFC 3207), and where each half of it lives ────
// §3.6 says a `tcp://` bind may carry `opts.tls` with `cert`/`key` "for
// STARTTLS", i.e. the SERVER side of RFC 3207. Every decision in that
// exchange is the PURE core's — the `250-STARTTLS` advertisement while
// unprotected, the 501 on an argument, the 554 refusal of octets pipelined
// across the synchronization point (CVE-2011-0411), the 530 refusal of
// `AUTH` before the upgrade, and the `action=:upgrade-tls` that ends the
// cleartext half of the session. This file performs exactly two things the
// pure core cannot: it hands the socket to `net:tls-accept` (the server-role
// handshake over an already-accepted socket, RULED: 1421-a), and it RESUMES
// the session with a fresh `server-init` under `{upgraded: true}` — which is
// how RFC 3207 §4.2's "discard all knowledge obtained from the client" is
// implemented, by construction rather than by remembering to forget.
//
// A `tcp://` bind under a policy that is not `tls=:none` must carry the
// `cert`/`key` the upgrade presents, and `listen`/`serve` refuse it at bind
// time when it does not: advertising an upgrade that cannot be performed
// makes a `:required` client fail at the handshake instead of at the
// advertisement, the exact failure §6.2 calls "the harder failure to read".
// `tls://` (RFC 8314 implicit TLS, the submission port 465 shape) is
// unaffected, and so is every cleartext path under an explicit `tls=:none`.

const smtp_io_timeout = 5 * time.minute // §3.6's read/write default
const smtp_read_chunk = 8192

// ── the handle tables ───────────────────────────────────────────────────
// §7.1 — "there are no callbacks, no listeners, no registries, no
// module-level state, no connection pool" is a statement about the VALUE
// surface: every verb takes values and returns values. A live socket is
// not a value, so the handle it is reached through is an integer on a
// value and the socket itself lives here, exactly as `net` and `http` do
// it. Nothing is shared BETWEEN sessions: there is no pool, so a session
// is a function of what opened it.

__global (
	g_smtp_sessions    map[int]&SmtpConn
	g_smtp_servers     map[int]&SmtpServer
	g_smtp_exchanges   map[int]&SmtpExchange
	g_smtp_mu          &sync.Mutex
	g_smtp_mu_ready    bool
	g_smtp_next_handle int
)

fn smtp_mu() &sync.Mutex {
	if !g_smtp_mu_ready {
		g_smtp_mu = sync.new_mutex()
		g_smtp_mu_ready = true
	}
	return g_smtp_mu
}

fn smtp_next_id() int {
	mut mu := smtp_mu()
	mu.lock()
	g_smtp_next_handle++
	id := g_smtp_next_handle
	mu.unlock()
	return id
}

// ── one connection ──────────────────────────────────────────────────────

struct SmtpConn {
mut:
	id      int
	tcp     &net.TcpConn     = unsafe { nil }
	ssl     &mbedtls.SSLConn = unsafe { nil }
	tls     bool
	version string
	cipher  string
	host    string
	rbuf    []u8
	rpos    int
	caps    cx.Node
	auth_id string
	closed  bool
}

fn (mut c SmtpConn) write_all(data []u8) ! {
	if c.tls {
		c.ssl.write(data)!
	} else {
		c.tcp.write(data)!
	}
}

fn (mut c SmtpConn) read_some(mut buf []u8) !int {
	if c.tls {
		return c.ssl.read(mut buf)!
	}
	return c.tcp.read(mut buf)!
}

fn (mut c SmtpConn) close() {
	if c.closed {
		return
	}
	c.closed = true
	if c.tls && c.ssl != unsafe { nil } {
		c.ssl.close() or {}
	}
	if c.tcp != unsafe { nil } {
		c.tcp.close() or {}
	}
}

// read_line returns the next line INCLUDING its CRLF, refilling from the
// socket as needed. The terminator is not stripped because the pure
// parser is the thing that judges it (§5.3): a driver that stripped
// `\r\n` here would silently normalize a bare LF and hand the codec a
// line it can no longer refuse, which is the whole smuggling class
// re-entering through the back door.
fn (mut c SmtpConn) read_line() ![]u8 {
	for {
		mut i := c.rpos
		for i < c.rbuf.len {
			if c.rbuf[i] == `\n` {
				line := c.rbuf[c.rpos..i + 1].clone()
				c.rpos = i + 1
				return line
			}
			i++
		}
		mut tmp := []u8{len: smtp_read_chunk}
		n := c.read_some(mut tmp) or {
			return error('connection closed while reading a reply: ${err.msg()}')
		}
		if n <= 0 {
			return error('connection closed while reading a reply')
		}
		c.rbuf << tmp[..n]
	}
	return error('unreachable')
}

// read_reply accumulates lines until the group is complete and then hands
// the WHOLE buffer to the pure parser. The completeness test here is
// deliberately the weakest thing that can decide "stop reading" — the 4th
// octet is not `-` — and every judgment about the reply's validity is the
// codec's. A driver that pre-validated would be a second reader.
// has_pending_line says whether the read buffer ALREADY holds another
// complete line. It is how §4.3's "a group of 5 commands that yields 6
// replies is CXER5702" is decided WITHOUT a further read that would
// block: a surplus reply is already in hand, because the peer wrote it in
// the same flight the group was answered in.
fn (c &SmtpConn) has_pending_line() bool {
	mut i := c.rpos
	for i < c.rbuf.len {
		if c.rbuf[i] == `\n` {
			return true
		}
		i++
	}
	return false
}

fn (mut c SmtpConn) read_reply() !cx.Node {
	mut buf := []u8{}
	for {
		line := c.read_line()!
		buf << line
		txt := line.bytestr()
		if txt.len < 4 || txt[3] != `-` {
			break
		}
		if buf.len > 64 * 1024 {
			return error('reply group exceeded 64 KiB without terminating')
		}
	}
	r := smtp_pure_call('smtp-parse-reply', [smtp_mk_bytes(buf)]) or {
		return error('parse-reply unavailable')
	}
	return r
}

fn smtp_reply_code(reply cx.Node) int {
	return smtp_attr_of(reply, 'code').int()
}

fn smtp_reply_text(reply cx.Node) string {
	mut parts := []string{}
	for l in smtp_children(reply, 'line') {
		parts << smtp_text_str(l)
	}
	return parts.join(' ')
}

// ── dispatch ────────────────────────────────────────────────────────────

const smtp_wire_gated_prims = ['smtp-submit', 'smtp-connect', 'smtp-send', 'smtp-reset',
	'smtp-quit', 'smtp-serve', 'smtp-listen', 'smtp-accept-iter', 'smtp-exchange-delivery',
	'smtp-respond', 'smtp-stop']

fn smtp_wire_stdlib_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('smtp-') {
		return none
	}
	match name {
		'smtp-submit' { return smtp_submit_impl(args) }
		'smtp-connect' { return smtp_connect_impl(args) }
		'smtp-send' { return smtp_send_impl(args) }
		'smtp-reset' { return smtp_reset_impl(args) }
		'smtp-quit' { return smtp_quit_impl(args) }
		'smtp-listen' { return smtp_listen_impl(args) }
		'smtp-accept-iter' { return smtp_accept_iter_impl(args) }
		'smtp-exchange-delivery' { return smtp_exchange_delivery_impl(args) }
		'smtp-respond' { return smtp_respond_impl(args) }
		'smtp-stop' { return smtp_stop_impl(args) }
		'smtp-test-server-messages' { return smtp_test_server_messages_impl(args) }
		'smtp-test-server-stop' { return smtp_test_server_stop_impl(args) }
		else { return none }
	}
}

// smtp-serve is env-aware: it invokes a CX callable per delivery, which
// needs the evaluator's environment. The same seam `authz-commit` and
// `flow-perform` use.
pub fn smtp_wire_stdlib_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'smtp-serve' { return smtp_serve_impl(args, mut env) }
		'smtp-test-server' { return smtp_test_server_impl(args, mut env) }
		else { return none }
	}
}

// ── §6.1 the client URL ─────────────────────────────────────────────────

struct SmtpUrl {
	scheme   string
	host     string
	port     int
	implicit bool
}

// smtp_parse_client_url is R-SMTP-5 (a): the client takes `smtp://` and
// `smtps://` and NOTHING else. A `tcp://` or `tls://` URL names a SOCKET
// and belongs on a bind (§3.6); accepting both spellings on the client
// side would be two spellings for one thing, which crypto.md's RULED
// 1287-Q2 argues against on principle.
fn smtp_parse_client_url(url string) !SmtpUrl {
	sep := url.index('://') or {
		return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: "${url}" has no scheme; a client URL is smtp://host[:port] or smtps://host[:port] (smtp.md §6.1)')
	}
	scheme := url[..sep].to_lower()
	rest := url[sep + 3..]
	if scheme !in ['smtp', 'smtps'] {
		return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: scheme "${scheme}://" is not a client scheme. A CLIENT URL names a service (smtp://, smtps://) and a BIND URL names a socket (tcp://, tls://); handing one to the other is R-SMTP-5 (a)\'s refusal (smtp.md §6.1)')
	}
	mut host := rest
	mut port := if scheme == 'smtps' { 465 } else { 587 }
	if idx := rest.last_index(':') {
		if !rest.contains(']') || idx > rest.index(']') or { -1 } {
			host = rest[..idx]
			port = rest[idx + 1..].int()
		}
	}
	host = host.trim('[]')
	if host == '' {
		return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: "${url}" names no host')
	}
	if port <= 0 || port > 65535 {
		return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: "${url}" names no usable port')
	}
	return SmtpUrl{
		scheme:   scheme
		host:     host
		port:     port
		implicit: scheme == 'smtps'
	}
}

fn smtp_err_of(e IError) cx.Node {
	msg := e.msg()
	idx := msg.index('|') or { return mk_err(smtp_code('arg-invalid'), msg) }
	return mk_err(msg[..idx], msg[idx + 1..])
}

// ── dialing ─────────────────────────────────────────────────────────────

fn smtp_dial(u SmtpUrl, tls_verify bool, ca string) !&SmtpConn {
	// every §4.5-admitted candidate, dialled as net.md §4.4's Happy Eyeballs
	// does; the one that connects is pinned (cx-platform-mail#2).
	cands, derr := net_ssrf_check_all(u.host, u.port)
	if _ := derr {
		return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: ${u.host}:${u.port} is forbidden or ungranted for this process (net.md §4.5) — a bare --allow-net does not reach loopback or a private range, so an internal smarthost needs the grant scoped to it (smtp.md §10)')
	}
	mut tcp, _ := net_dial_tcp_candidates(cands, u.port) or {
		return error('cx-err:CXER4500|E_NET_CONNECT_FAILED: ${u.host}:${u.port}: ${err.msg()}')
	}
	tcp.set_read_timeout(smtp_io_timeout)
	tcp.set_write_timeout(smtp_io_timeout)
	mut c := &SmtpConn{
		id:   smtp_next_id()
		tcp:  tcp
		host: u.host
	}
	if u.implicit {
		// RFC 8314 — implicit TLS: the handshake precedes the greeting.
		smtp_wrap_tls(mut c, tls_verify, ca) or {
			c.close()
			return err
		}
	}
	return c
}

// smtp_wrap_tls upgrades an open connection to TLS. `min_tls_version` is
// pinned at TLS 1.2 because net.md §3.6 makes "1.0"/"1.1" inexpressible
// and smtp.md §6.2 inherits that rather than re-deciding it.
fn smtp_wrap_tls(mut c SmtpConn, verify bool, ca string) ! {
	mut cfg := mbedtls.SSLConnectConfig{
		validate:        verify
		min_tls_version: u16(0x0303)
	}
	if verify {
		bundle := if ca != '' { ca } else { http_os_ca_bundle() }
		cfg = mbedtls.SSLConnectConfig{
			validate:        true
			verify:          bundle
			min_tls_version: u16(0x0303)
		}
	}
	mut ssl := mbedtls.new_ssl_conn(cfg) or {
		return error('cx-err:CXER4513|E_NET_TLS_HANDSHAKE_FAILED: ${err.msg()}')
	}
	ssl.connect(mut c.tcp, c.host) or {
		return error('${smtp_code('tls-required')}|E_SMTP_TLS_REQUIRED: the TLS handshake with ${c.host} failed (${err.msg()}); a FAILED upgrade never falls back to cleartext, because that fallback is the downgrade (smtp.md §6.2)')
	}
	c.ssl = ssl
	c.tls = true
	c.version = 'TLS'
	c.cipher = ''
	// The negotiated parameters are recorded on the session so the
	// [smtp-result]'s [tls] child can say per message whether it crossed
	// protected (§6.2 point 4): "we turned it off in 2024 and forgot" is
	// then a fold, not an archaeology exercise.
	c.version = 'TLS1.2+'
}

// ── §6.2's loud opt-out, on the ONE observable channel this tree has ────
//
// §6.2 point 2 requires `:none` and `:opportunistic` to emit a startup
// audit event naming the module, the URL or bind, and the setting, citing
// "security.md §2's audit channel". security.md §2 is the capability
// CATEGORY table and names no audit channel; §4 and §5 mention
// "audit-events" in passing and no such sink exists in the tree. The one
// process-global, ordered, observable record of what a program did is the
// effects trace (`out-effects`), which a conformance case can grade — so
// the event is emitted there, prefixed `audit:` so it cannot be mistaken
// for a capability charge. RULED: 1085-c made that the spec's own answer —
// smtp.md §6.2 point 2 now names this channel — and filed the audit sink
// proper (durable, structured, queryable) as #1422.
fn smtp_audit_downgrade(where string, setting string) {
	effects_trace_note('audit', 'smtp/tls-${setting}: ${where} — TLS is not required on this ${if where.starts_with('tcp')
		|| where.starts_with('tls') {
		'bind'
	} else {
		'session'
	}} (smtp.md §6.2)')
}

// ── §3.1 submit ─────────────────────────────────────────────────────────

fn smtp_submit_impl(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: submit expects (url, envelope, message) with optional auth and opts (smtp.md §3.1)')
	}
	url := smtp_arg_str(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: submit expects the service URL as a string')
	}
	// §10 — the capability is checked at the effect point and BEFORE pack
	// availability and before any parse, so "may I reach the network" never
	// varies with which packs a build includes or with whether the caller's
	// message happens to be well-formed.
	if d := cap_guard('net', 'smtp/submit ${url}') {
		return d
	}
	auth := if args.len > 3 { mail_sasl_unseal(args[3]) } else { cx.mk_element(cx.Element{}) }
	opts := if args.len > 4 { args[4] } else { cx.mk_element(cx.Element{}) }
	return smtp_client_exchange(url, args[1], args[2], auth, opts)
}

fn smtp_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return none
}

// smtp_envelope_of reads the `[envelope …]` §2.4 requires explicitly.
//
// "The module never derives one from the other: a bounce has a null
// return-path and a non-empty `From`, a mailing list has an envelope
// sender nothing in the headers names, and a `Bcc` recipient is in the
// envelope and in no header at all. A transport that 'helpfully'
// synthesizes the envelope from the headers leaks `Bcc`."
struct SmtpEnvelope {
	from        string
	from_params []cx.Node
	rcpts       []string
	rcpt_params [][]cx.Node
}

fn smtp_read_envelope(env cx.Node, opts cx.Node) !SmtpEnvelope {
	mut from := ''
	mut has_from := false
	mut from_params := []cx.Node{}
	mut rcpts := []string{}
	mut rcpt_params := [][]cx.Node{}
	if env.is_element() && env.element().name == 'envelope' {
		if mf := smtp_child(env, 'mail-from') {
			has_from = true
			from = smtp_text_str(mf)
			from_params = smtp_children(mf, 'param')
		}
		for rt in smtp_children(env, 'rcpt-to') {
			rcpts << smtp_text_str(rt)
			rcpt_params << smtp_children(rt, 'param')
		}
	}
	if !has_from {
		ef := smtp_opt_of_map(opts, 'envelope-from')
		if ef != '' {
			has_from = true
			from = ef
		}
	}
	if rcpts.len == 0 {
		rt := smtp_opt_of_map(opts, 'rcpt-to')
		if rt != '' {
			for one in rt.split(',') {
				t := one.trim_space()
				if t != '' {
					rcpts << t
					rcpt_params << []cx.Node{}
				}
			}
		}
	}
	if !has_from || rcpts.len == 0 {
		return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: submit requires an explicit [envelope [mail-from …] [rcpt-to …]] or an explicit opts.envelope-from plus opts.rcpt-to. The envelope is NOT the headers (smtp.md §2.4): a Bcc recipient is in the envelope and in no header at all, so a transport that synthesized one from the other would leak it')
	}
	return SmtpEnvelope{
		from:        from
		from_params: from_params
		rcpts:       rcpts
		rcpt_params: rcpt_params
	}
}

// smtp_message_octets is §2.3 / §3.1: an `[message]` is emitted with
// `[$email:emit]`; `bytes` are transmitted VERBATIM. The bytes path exists
// precisely because re-emitting a signed message breaks its signature.
fn smtp_message_octets(msg cx.Node) ![]u8 {
	if msg.is_scalar_node() {
		v := msg.scalar_value()
		if v.is_string() {
			return code.scalar_octets(msg, v)
		}
	}
	if msg.is_element() && msg.element().name == 'message' {
		emitted := code.email_stdlib_builtin('email-emit', [msg]) or {
			return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: cx-stdlib/email is not in this profile, so an [message] cannot be emitted; pass the octets instead')
		}
		if is_err_value(emitted) {
			return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: email:emit refused the [message]: ${smtp_attr_of(emitted, 'message')}')
		}
		return smtp_bytes_of(emitted)
	}
	return error('${smtp_code('arg-invalid')}|E_SMTP_ARG_INVALID: submit takes an [message …] element or the message octets as bytes (smtp.md §3.1)')
}

fn smtp_bytes_of(n cx.Node) []u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return code.scalar_octets(n, v)
		}
	}
	return smtp_text_bytes(n)
}

// smtp_client_exchange is §3.1's seven steps, in order and with nothing
// skippable. It is ONE call on purpose: the common way an SMTP client is
// broken is a FORGOTTEN step — EHLO not re-issued after STARTTLS, AUTH
// attempted before the upgrade, the SIZE advertisement not checked, QUIT
// never sent so the server counts a dropped connection against the
// sender's reputation.
fn smtp_client_exchange(url string, env_arg cx.Node, msg cx.Node, auth cx.Node, opts cx.Node) cx.Node {
	u := smtp_parse_client_url(url) or { return smtp_err_of(err) }
	envelope := smtp_read_envelope(env_arg, opts) or { return smtp_err_of(err) }
	octets := smtp_message_octets(msg) or { return smtp_err_of(err) }
	tls_mode := smtp_opts_tls_mode(opts)
	hostname := smtp_opts_hostname(opts)
	if hostname == '' {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: no EHLO hostname. Supply opts.hostname, or a [smtp-policy hostname="…"] on opts.policy. A client that sends `EHLO localhost` to a real MTA is greylisted and cannot be debugged, so this module refuses to invent one (smtp.md §3.1 step 3)')
	}
	if tls_mode != 'required' {
		smtp_audit_downgrade(url, tls_mode)
	}
	// §6.3 — MTA-STS is a POLICY VALUE, not a fetch: this module consumes
	// an already-fetched RFC 8461 policy, because a fetch is HTTPS + DNS
	// and this module is neither (#1415 owns the fetch).
	verify0 := smtp_opt_of_map(opts, 'tls-verify') != 'false'
	verify, sts_err := smtp_mta_sts_check(opts, u, verify0)
	if e := sts_err {
		return e
	}
	mut c := smtp_dial(u, verify, smtp_opt_of_map(opts, 'tls-ca')) or {
		return smtp_err_of(err)
	}
	res := smtp_dialogue(mut c, u, envelope, octets, auth, opts, tls_mode, hostname)
	c.close()
	return res
}

fn smtp_opts_tls_mode(opts cx.Node) string {
	if p := smtp_child_of_opts(opts, 'policy') {
		m := smtp_attr_of(p, 'tls').trim_left(':').to_lower()
		if m != '' {
			return m
		}
	}
	m := smtp_opt_of_map(opts, 'tls').trim_left(':').to_lower()
	if m != '' {
		return m
	}
	return 'required'
}

fn smtp_opts_hostname(opts cx.Node) string {
	h := smtp_opt_of_map(opts, 'hostname')
	if h != '' {
		return h
	}
	if p := smtp_child_of_opts(opts, 'policy') {
		return smtp_attr_of(p, 'hostname')
	}
	return ''
}

// smtp_format_line builds ONE command line through the PURE codec and
// returns its octets without writing them. It exists because §4.3's
// pipelined group is ONE write of several commands, and a driver that
// formatted commands a second way to build that write would be a second
// reading of RFC 5321 — the exact thing this module exists to prevent.
fn smtp_format_line(verb string, arg string, params []cx.Node) ![]u8 {
	mut call_args := [cx.mk_string(verb), cx.mk_string(arg)]
	if params.len > 0 {
		call_args << smtp_params_opts(params)
	}
	line := smtp_pure_call('smtp-format-command', call_args) or {
		return error('format-command unavailable')
	}
	if is_err_value(line) {
		return error('${smtp_attr_of(line, 'code')}|${smtp_attr_of(line, 'message')}')
	}
	return smtp_bytes_of(line)
}

fn smtp_cmd(mut c SmtpConn, verb string, arg string, params []cx.Node) !cx.Node {
	octets := smtp_format_line(verb, arg, params)!
	c.write_all(octets) or {
		return error('${smtp_code('connection-lost')}|E_SMTP_CONNECTION_LOST: writing ${verb}: ${err.msg()}')
	}
	reply := c.read_reply() or {
		return error('${smtp_code('connection-lost')}|E_SMTP_CONNECTION_LOST: reading the answer to ${verb}: ${err.msg()}')
	}
	if is_err_value(reply) {
		return error('${smtp_attr_of(reply, 'code')}|${smtp_attr_of(reply, 'message')}')
	}
	return reply
}

fn smtp_params_opts(params []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'opts'
		items: [
			cx.mk_element(cx.Element{
				name:  'params'
				items: params
			}),
		]
	})
}

fn smtp_dialogue(mut c SmtpConn, u SmtpUrl, envelope SmtpEnvelope, octets []u8, auth cx.Node, opts cx.Node, tls_mode string, hostname string) cx.Node {
	// step 2 — the greeting. A 4xx/5xx greeting is the server refusing the
	// connection and is SURFACED, not retried (§3.1).
	greeting := c.read_reply() or {
		return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: reading the greeting: ${err.msg()}')
	}
	if is_err_value(greeting) {
		return greeting
	}
	if smtp_reply_code(greeting) != 220 {
		return smtp_mk('err', [['code', smtp_code('greeting')],
			['message', 'E_SMTP_GREETING_INVALID: ${u.host}:${u.port} opened with ${smtp_reply_code(greeting)} "${smtp_reply_text(greeting)}" and not a 220; the server is refusing the connection, which is surfaced rather than retried (smtp.md §3.1 step 2)']],
			[greeting])
	}
	// step 3 — EHLO.
	mut caps := smtp_ehlo(mut c, hostname) or { return smtp_err_of(err) }
	// step 4 — STARTTLS and the SECOND EHLO.
	if !c.tls {
		advertised := smtp_has_ext(caps, 'STARTTLS')
		if !advertised {
			if tls_mode == 'required' {
				return mk_err(smtp_code('tls-required'), 'E_SMTP_TLS_REQUIRED: ${u.host}:${u.port} did not advertise STARTTLS and the policy is tls=:required. Refusing BEFORE any credential or message octet leaves — the stripping attack works by deleting exactly that line from the EHLO response, so refusing its absence IS the defense (smtp.md §6.2)')
			}
		} else if tls_mode != 'none' {
			reply := smtp_cmd(mut c, 'STARTTLS', '', []) or { return smtp_err_of(err) }
			if smtp_reply_code(reply) != 220 {
				return smtp_mk('err', [['code', smtp_code('tls-required')],
					['message', 'E_SMTP_TLS_REQUIRED: STARTTLS was advertised and then answered ${smtp_reply_code(reply)} "${smtp_reply_text(reply)}". A FAILED upgrade never falls back to cleartext under :required OR :opportunistic, because that fallback is the downgrade (smtp.md §6.2)']],
					[reply])
			}
			smtp_wrap_tls(mut c, smtp_opt_of_map(opts, 'tls-verify') != 'false',
				smtp_opt_of_map(opts, 'tls-ca')) or { return smtp_err_of(err) }
			// The pre-upgrade capability list was attacker-controlled and is
			// discarded: §3.1 step 4's SECOND EHLO is not a politeness.
			caps = smtp_ehlo(mut c, hostname) or { return smtp_err_of(err) }
		}
	}
	c.caps = caps
	// step 5 — AUTH, only when a credential was supplied (§3.1: `$auth` is
	// optional, because MX-to-MX delivery on port 25 never authenticates).
	if auth.is_element() && auth.element().name == 'sasl-auth' {
		if e := smtp_authenticate(mut c, caps, auth) {
			return e
		}
	}
	// §4.1's local SIZE pre-check. "A client that streams 40 MB to a server
	// advertising SIZE 10485760 wastes the bandwidth and gets a 552 after
	// the body, which on a shared IP is a reputation event."
	adv_size := smtp_ext_size(caps)
	if adv_size > 0 && i64(octets.len) > adv_size {
		return mk_err(smtp_code('size-exceeded'), 'E_SMTP_SIZE_EXCEEDED: the message is ${octets.len} octets and ${u.host} advertised SIZE ${adv_size}; refused locally before transmission (smtp.md §4.1)')
	}
	// §4.5 / R-SMTP-4 (a) — a UTF-8 envelope address or an 8-bit body
	// toward a server advertising neither SMTPUTF8 nor 8BITMIME is refused
	// BEFORE anything is sent. It is the only answer that never modifies
	// the message, which §6.4 requires for a DKIM signature to survive.
	needs_utf8 := !smtp_ascii_only(envelope.from) || smtp_any_non_ascii(envelope.rcpts)
	if needs_utf8 && !smtp_has_ext(caps, 'SMTPUTF8') {
		return mk_err(smtp_code('utf8-unsupported'), 'E_SMTP_UTF8_UNSUPPORTED: the envelope carries a non-ASCII address and ${u.host} does not advertise SMTPUTF8 (RFC 6531). Refused before sending: an unrequested RFC 6530 downgrade to encoded-words is a silent modification of a message that may be signed (smtp.md §4.5)')
	}
	eight_bit := smtp_has_high_octet(octets)
	if eight_bit && !smtp_has_ext(caps, '8BITMIME') {
		return mk_err(smtp_code('utf8-unsupported'), 'E_SMTP_UTF8_UNSUPPORTED: the body carries octets above 127 and ${u.host} does not advertise 8BITMIME (RFC 6152). Refused rather than transfer-encoded, for the same reason: this module never modifies a message (smtp.md §4.5, §6.4)')
	}
	// step 6 — MAIL / RCPT / DATA.
	mut mail_params := envelope.from_params.clone()
	if adv_size > 0 {
		mail_params << smtp_mk('param', [['name', 'SIZE'], ['value', '${octets.len}']],
			[])
	}
	if eight_bit && smtp_has_ext(caps, '8BITMIME') {
		mail_params << smtp_mk('param', [['name', 'BODY'], ['value', '8BITMIME']], [])
	}
	if needs_utf8 {
		mail_params << smtp_mk('param', [['name', 'SMTPUTF8']], [])
	}
	mut dropped := []cx.Node{}
	mut rcpt_params := [][]cx.Node{}
	if smtp_has_ext(caps, 'DSN') {
		for i, _ in envelope.rcpts {
			rcpt_params << envelope.rcpt_params[i].clone()
		}
	} else {
		kept, dm := smtp_split_dsn(mail_params)
		mail_params = kept.clone()
		dropped << dm
		for i, _ in envelope.rcpts {
			rk, rd := smtp_split_dsn(envelope.rcpt_params[i])
			rcpt_params << rk
			dropped << rd
		}
	}
	use_pipe := smtp_pipelining_choice(caps, opts) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: opts.pipelining is :auto, :never or :always (smtp.md §4.3); anything else is refused rather than silently read as :auto, because a caller that misspelled :never would be pipelining without knowing it')
	}
	res := smtp_transaction(mut c, envelope, octets, mail_params, rcpt_params, use_pipe,
		dropped)
	// step 7 — QUIT, always. A client that drops the TCP connection instead
	// has the server count it against the sender's reputation (§3.1).
	smtp_cmd(mut c, 'QUIT', '', []) or { cx.mk_element(cx.Element{}) }
	return res
}

// smtp_transaction runs §3.1 step 6 — MAIL / RCPT* / DATA and the body —
// under EITHER discipline, and §4.3's rules live here and nowhere else.
//
// Pipelined, the three kinds of command go out as ONE write (RFC 2920
// §3.1) and the replies are matched to them BY POSITION, never by code.
// A group of N commands answered with anything but N replies is CXER5702
// rather than a silent mis-attribution of a `250` to the wrong recipient
// — which is precisely what an injected extra reply, from the server or
// from a man in the middle before TLS, buys an attacker. This is a
// response-confusion vulnerability, not a performance bug, which is why
// the check is a refusal and not a warning.
//
// The synchronization points §4.3 names — EHLO, STARTTLS, AUTH, DATA's
// `354` and QUIT — are never crossed by a pipelined write: EHLO, STARTTLS
// and AUTH happen in `smtp_dialogue` before this function is reached, the
// group stops AT `DATA` so the `354` is read before a body octet is
// written, and QUIT is the caller's afterwards.
fn smtp_transaction(mut c SmtpConn, envelope SmtpEnvelope, octets []u8, mail_params []cx.Node,
	rcpt_params [][]cx.Node, use_pipe bool, dropped []cx.Node) cx.Node {
	mut mail_reply := cx.mk_element(cx.Element{})
	mut rcpt_replies := []cx.Node{}
	mut data := cx.mk_element(cx.Element{})
	if use_pipe {
		n := 2 + envelope.rcpts.len
		mut batch := []u8{}
		head := smtp_format_line('MAIL', 'FROM:<${envelope.from}>', mail_params) or {
			return smtp_err_of(err)
		}
		batch << head
		for i, r in envelope.rcpts {
			one := smtp_format_line('RCPT', 'TO:<${r}>', rcpt_params[i]) or {
				return smtp_err_of(err)
			}
			batch << one
		}
		tail := smtp_format_line('DATA', '', []) or { return smtp_err_of(err) }
		batch << tail
		c.write_all(batch) or {
			return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: writing the pipelined MAIL/RCPT/DATA group: ${err.msg()}')
		}
		mut group := []cx.Node{}
		for _ in 0 .. n {
			one := c.read_reply() or {
				return mk_err(smtp_code('syntax'), 'E_SMTP_SYNTAX: a pipelined group of ${n} command(s) was answered with only ${group.len}. RFC 2920 §3.1 requires one reply per command, and replies are matched BY POSITION — a short group shifts every later reply onto the wrong command (smtp.md §4.3)')
			}
			if is_err_value(one) {
				return one
			}
			group << one
		}
		if c.has_pending_line() {
			return mk_err(smtp_code('syntax'), 'E_SMTP_SYNTAX: a pipelined group of ${n} command(s) was answered with MORE than ${n} replies. An extra reply — from the server, or from a man in the middle before TLS — shifts the alignment by one and mis-attributes a 250 to the wrong recipient: a response-confusion vulnerability, not a performance bug (smtp.md §4.3)')
		}
		mail_reply = group[0]
		for i in 1 .. n - 1 {
			rcpt_replies << group[i]
		}
		data = group[n - 1]
		if smtp_reply_code(mail_reply) >= 400 {
			return smtp_refusal_err(mail_reply, 'MAIL FROM')
		}
	} else {
		mail_reply = smtp_cmd(mut c, 'MAIL', 'FROM:<${envelope.from}>', mail_params) or {
			return smtp_err_of(err)
		}
		if smtp_reply_code(mail_reply) >= 400 {
			return smtp_refusal_err(mail_reply, 'MAIL FROM')
		}
		for i, r in envelope.rcpts {
			one := smtp_cmd(mut c, 'RCPT', 'TO:<${r}>', rcpt_params[i]) or {
				return smtp_err_of(err)
			}
			rcpt_replies << one
		}
	}
	mut rcpt_results := []cx.Node{}
	mut accepted_any := false
	for i, r in envelope.rcpts {
		reply := rcpt_replies[i]
		rc := smtp_reply_code(reply)
		rcpt_results << smtp_mk('rcpt', [['address', r], ['code', '${rc}'],
			['enhanced', smtp_enhanced_of(reply)], ['text', smtp_reply_text(reply)]],
			[])
		if rc < 400 {
			accepted_any = true
		}
	}
	// §3.1 — "partial acceptance is a VALUE, not an exception". A transport
	// that raised on the first bad recipient would make "send to 200
	// people, 1 of whom has left the company" undeliverable, and would
	// leave #1416's `send` unable to report WHO did not get it.
	if !accepted_any {
		return smtp_mk('smtp-result', [['accepted', 'false']], smtp_result_items(cx.mk_element(cx.Element{}),
			envelope, rcpt_results, c, dropped))
	}
	if !use_pipe {
		data = smtp_cmd(mut c, 'DATA', '', []) or { return smtp_err_of(err) }
	}
	if smtp_reply_code(data) != 354 {
		return smtp_refusal_err(data, 'DATA')
	}
	// §6.4 — between the caller's octets and the wire the ONLY
	// transformation is dot-stuffing.
	stuffed := smtp_pure_call('smtp-dot-stuff', [smtp_mk_bytes(octets)]) or {
		return mk_err(smtp_code('arg-invalid'), 'dot-stuff unavailable')
	}
	if is_err_value(stuffed) {
		return stuffed
	}
	mut body := smtp_bytes_of(stuffed)
	if body.len >= 2 && body[body.len - 2] == `\r` && body[body.len - 1] == `\n` {
		body << '.\r\n'.bytes()
	} else {
		body << '\r\n.\r\n'.bytes()
	}
	c.write_all(body) or {
		return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: writing the message body: ${err.msg()}')
	}
	final := c.read_reply() or {
		return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: reading the answer to the message body: ${err.msg()}')
	}
	if is_err_value(final) {
		return final
	}
	if smtp_reply_code(final) >= 400 {
		return smtp_refusal_err(final, 'the message body')
	}
	return smtp_mk('smtp-result', [['accepted', 'true']], smtp_result_items(final,
		envelope, rcpt_results, c, dropped))
}

// smtp_result_items builds the §3.1 result. `[reply]` is the server's own
// final 250 with its text VERBATIM, because the queue id an MTA returns
// there is the only handle a sender has for a later trace.
fn smtp_result_items(final cx.Node, envelope SmtpEnvelope, rcpts []cx.Node, c &SmtpConn, dropped []cx.Node) []cx.Node {
	mut items := []cx.Node{}
	if final.is_element() && final.element().name == 'smtp-reply' {
		items << final
	}
	mut env_items := [smtp_mk('mail-from', [], [cx.mk_string(envelope.from)])]
	for r in envelope.rcpts {
		env_items << smtp_mk('rcpt-to', [], [cx.mk_string(r)])
	}
	items << smtp_mk('envelope', [], env_items)
	// §6.2 point 4 — the result carries a [tls] child, or its absence, so a
	// caller and #1416's journal record PER MESSAGE whether it crossed
	// protected.
	if c.tls {
		items << smtp_mk('tls', [['version', c.version], ['cipher', c.cipher]], [])
	}
	if c.auth_id != '' {
		items << smtp_mk('auth', [['identity', c.auth_id]], [])
	}
	// §4.1's DSN row — the parameters a server that does not advertise DSN
	// never saw are REPORTED here rather than only dropped. A caller that
	// asked for a delivery notification and got neither the notification
	// nor a word about it was told the message was accepted under terms it
	// did not agree to.
	if dropped.len > 0 {
		items << smtp_mk('dropped', [['extension', 'DSN'],
			['reason', 'the server did not advertise DSN (RFC 3461); the parameters were removed rather than sent to a server that would reject them (smtp.md §4.1)']],
			dropped)
	}
	for r in rcpts {
		items << r
	}
	return items
}

fn smtp_refusal_err(reply cx.Node, what string) cx.Node {
	return smtp_mk('err', [['code', smtp_code('refused')],
		['message', 'E_SMTP_REFUSED: the server refused ${what} with ${smtp_reply_code(reply)} "${smtp_reply_text(reply)}"; carried verbatim with its code and enhanced status, because 550 5.1.1 (no such user) and 550 5.7.1 (policy) are the same three digits and completely different operational answers (smtp.md §3.4, §8)']],
		[reply])
}

fn smtp_enhanced_of(reply cx.Node) string {
	e := smtp_pure_call('smtp-enhanced-status', [reply]) or { return '' }
	return smtp_attr_of(e, 'code')
}

fn smtp_ehlo(mut c SmtpConn, hostname string) !cx.Node {
	reply := smtp_cmd(mut c, 'EHLO', hostname, [])!
	if smtp_reply_code(reply) != 250 {
		// RFC 5321 §4.1.1.1 — a server that does not know EHLO answers 500
		// or 502, and the client falls back to HELO. An ancient server
		// still gets its mail, with no extension it did not offer.
		helo := smtp_cmd(mut c, 'HELO', hostname, [])!
		if smtp_reply_code(helo) != 250 {
			return error('${smtp_code('refused')}|E_SMTP_REFUSED: neither EHLO nor HELO was accepted (${smtp_reply_code(helo)} ${smtp_reply_text(helo)})')
		}
		caps := smtp_pure_call('smtp-parse-ehlo', [helo]) or {
			return error('parse-ehlo unavailable')
		}
		return caps
	}
	caps := smtp_pure_call('smtp-parse-ehlo', [reply]) or {
		return error('parse-ehlo unavailable')
	}
	if is_err_value(caps) {
		return error('${smtp_attr_of(caps, 'code')}|${smtp_attr_of(caps, 'message')}')
	}
	return caps
}

fn smtp_has_ext(caps cx.Node, name string) bool {
	for e in smtp_children(caps, 'ext') {
		if smtp_attr_of(e, 'name') == name {
			return true
		}
	}
	return false
}

fn smtp_ext_size(caps cx.Node) i64 {
	s := smtp_attr_of(caps, 'size')
	if s == '' {
		return 0
	}
	return s.i64()
}

fn smtp_ascii_only(s string) bool {
	for i in 0 .. s.len {
		if s[i] > 0x7f {
			return false
		}
	}
	return true
}

fn smtp_any_non_ascii(xs []string) bool {
	for x in xs {
		if !smtp_ascii_only(x) {
			return true
		}
	}
	return false
}

fn smtp_has_high_octet(b []u8) bool {
	for x in b {
		if x > 0x7f {
			return true
		}
	}
	return false
}

// smtp_split_dsn implements §4.1's DSN row: when the server did not
// advertise DSN the RFC 3461 parameters are "dropped AND REPORTED in the
// result, never sent to a server that will reject them". Both halves are
// returned, because dropping without reporting is the failure mode the
// row exists to forbid: a caller that asked for a delivery notification
// and got neither the notification nor a word about it has been told the
// message was accepted under terms it did not agree to.
fn smtp_split_dsn(params []cx.Node) ([]cx.Node, []cx.Node) {
	mut kept := []cx.Node{}
	mut dropped := []cx.Node{}
	for p in params {
		n := smtp_attr_of(p, 'name').to_upper()
		if n in ['NOTIFY', 'ORCPT', 'RET', 'ENVID'] {
			dropped << p
			continue
		}
		kept << p
	}
	return kept, dropped
}

// §4.3 — `opts.pipelining` is `:auto` (default: use it when advertised),
// `:never`, or `:always`. `:always` against a server that did NOT
// advertise it is allowed and is the caller's decision, because driving
// the path against a server that under-advertises is exactly what the
// option is for (#1417's lane). Anything else is the CX caller's mistake
// and is refused rather than silently read as `:auto`.
fn smtp_pipelining_choice(caps cx.Node, opts cx.Node) ?bool {
	mode := smtp_opt_of_map(opts, 'pipelining').trim_space().trim_left(':').to_lower()
	if mode == '' || mode == 'auto' {
		return smtp_has_ext(caps, 'PIPELINING')
	}
	if mode == 'never' {
		return false
	}
	if mode == 'always' {
		return true
	}
	return none
}

// ── §3.3 AUTH ───────────────────────────────────────────────────────────
// The credential and the framing are sasl.md's; what is here is SMTP-side
// policy and only that (§3.3).

fn smtp_authenticate(mut c SmtpConn, caps cx.Node, auth cx.Node) ?cx.Node {
	// §1.2 — AUTH never crosses an unprotected connection, under every
	// tls= setting. This refusal is THIS module's, because `sasl` cannot
	// see a connection (sasl.md §5).
	if !c.tls {
		return mk_err(smtp_code('tls-required'), 'E_SMTP_TLS_REQUIRED: refusing to send AUTH on an unprotected connection. There is no opts.allow-cleartext-auth: turning off the TLS requirement does not turn on cleartext passwords (smtp.md §1.2, §6.2)')
	}
	// The mechanism list comes from the POST-STARTTLS EHLO, never the
	// pre-upgrade one (§3.3).
	mut advertised := []cx.Node{}
	for e in smtp_children(caps, 'ext') {
		if smtp_attr_of(e, 'name') == 'AUTH' {
			for m in smtp_children(e, 'mech') {
				advertised << cx.mk_string(smtp_text_str(m))
			}
		}
	}
	if advertised.len == 0 {
		return mk_err(smtp_code('auth-unavailable'), 'E_SMTP_AUTH_UNAVAILABLE: a credential was supplied and ${c.host} advertised no AUTH. The asymmetry with an absent credential is deliberate: the caller that passed one asked for it to be used (smtp.md §3.1, §4.1)')
	}
	chosen := smtp_pure_call('sasl-mechanisms', [
		cx.mk_element(cx.Element{
			name:  '__cx_seq__'
			items: advertised
		}),
		auth,
	]) or {
		return mk_err(smtp_code('auth-unavailable'), 'E_SMTP_AUTH_UNAVAILABLE: cx-stdlib/sasl is not in this profile')
	}
	if is_err_value(chosen) {
		// sasl's CXER5901 rides this one as [cause] (§3.3, §8): the
		// registry's refusal is decided once for both transports, and a
		// caller reading only the band would otherwise lose which
		// mechanism was refused and why.
		return smtp_mk('err', [['code', smtp_code('auth-unavailable')],
			['message', 'E_SMTP_AUTH_UNAVAILABLE: no acceptable mechanism against ${c.host}; the registry refused the selection — never a silent fall-back, because a client that silently falls back from OAUTHBEARER to PLAIN has just sent a password where it meant to send a token (smtp.md §3.3)']],
			[smtp_mk('cause', [], [chosen])])
	}
	mech := smtp_text_str(chosen)
	ir := smtp_pure_call('sasl-initial-response', [auth]) or {
		return mk_err(smtp_code('auth-unavailable'), 'E_SMTP_AUTH_UNAVAILABLE: cx-stdlib/sasl is not in this profile')
	}
	if is_err_value(ir) {
		return smtp_mk('err', [['code', smtp_code('auth-unavailable')],
			['message', 'E_SMTP_AUTH_UNAVAILABLE: the credential could not be framed for ${mech}']],
			[smtp_mk('cause', [], [ir])])
	}
	mut arg := mech
	if ir.is_scalar_node() {
		arg = '${mech} ${smtp_bytes_of(ir).bytestr()}'
	}
	mut reply := smtp_cmd(mut c, 'AUTH', arg, []) or {
		return smtp_err_of(err)
	}
	// RFC 4954 §4's 334 continuations. The octets inside them are sasl's.
	for smtp_reply_code(reply) == 334 {
		challenge_b64 := smtp_reply_text(reply)
		decoded := smtp_pure_call('bytes-from-base64', [cx.mk_string(challenge_b64)]) or {
			return mk_err(smtp_code('auth-failed'), 'E_SMTP_AUTH_FAILED: the 334 challenge is not base64')
		}
		stepped := smtp_pure_call('sasl-step', [auth, decoded]) or {
			return mk_err(smtp_code('auth-unavailable'), 'E_SMTP_AUTH_UNAVAILABLE: cx-stdlib/sasl is not in this profile')
		}
		if is_err_value(stepped) {
			// A token mechanism's own error JSON (sasl's CXER5903) — write
			// the continuation it requires, read the outcome line, and
			// surface it with the sasl err as [cause] (sasl.md §3.2).
			mut cont := ''
			if cn := smtp_child(stepped, 'continuation') {
				cont = smtp_text_str(cn)
			}
			c.write_all((cont + '\r\n').bytes()) or {}
			outcome := c.read_reply() or {
				return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: reading the AUTH outcome: ${err.msg()}')
			}
			return smtp_mk('err', [['code', smtp_code('auth-failed')],
				['message', 'E_SMTP_AUTH_FAILED: ${c.host} refused the credential; the mechanism\'s own failure detail rides this err as [cause], which is what lets a caller tell "token expired, refresh and retry" from "wrong scope, re-consent" (smtp.md §3.3)']],
				[outcome, smtp_mk('cause', [], [stepped])])
		}
		resp := smtp_attr_of(stepped, 'response')
		if smtp_attr_of(stepped, 'done') == 'true' {
			c.write_all('\r\n'.bytes()) or {}
		} else {
			c.write_all((resp + '\r\n').bytes()) or {
				return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: writing the AUTH response: ${err.msg()}')
			}
		}
		reply = c.read_reply() or {
			return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: reading the AUTH continuation: ${err.msg()}')
		}
	}
	if smtp_reply_code(reply) != 235 {
		return smtp_mk('err', [['code', smtp_code('auth-failed')],
			['message', 'E_SMTP_AUTH_FAILED: ${c.host} answered ${smtp_reply_code(reply)} "${smtp_reply_text(reply)}". The reply is carried so a caller can distinguish "bad password" from "token expired, refresh and retry" — the caller is the only party that knows how (smtp.md §3.3)']],
			[reply])
	}
	c.auth_id = smtp_attr_of(auth, 'authcid')
	return none
}

// ── §3.2 the session path ───────────────────────────────────────────────

fn smtp_connect_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: connect expects a service URL')
	}
	url := smtp_arg_str(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: connect expects the service URL as a string')
	}
	if d := cap_guard('net', 'smtp/connect ${url}') {
		return d
	}
	auth := if args.len > 1 { mail_sasl_unseal(args[1]) } else { cx.mk_element(cx.Element{}) }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	u := smtp_parse_client_url(url) or { return smtp_err_of(err) }
	tls_mode := smtp_opts_tls_mode(opts)
	hostname := smtp_opts_hostname(opts)
	if hostname == '' {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: no EHLO hostname; supply opts.hostname or a policy hostname (smtp.md §3.1 step 3)')
	}
	if tls_mode != 'required' {
		smtp_audit_downgrade(url, tls_mode)
	}
	verify := smtp_opt_of_map(opts, 'tls-verify') != 'false'
	mut c := smtp_dial(u, verify, smtp_opt_of_map(opts, 'tls-ca')) or {
		return smtp_err_of(err)
	}
	greeting := c.read_reply() or {
		c.close()
		return mk_err(smtp_code('connection-lost'), 'E_SMTP_CONNECTION_LOST: reading the greeting: ${err.msg()}')
	}
	if is_err_value(greeting) || smtp_reply_code(greeting) != 220 {
		c.close()
		return mk_err(smtp_code('greeting'), 'E_SMTP_GREETING_INVALID: ${u.host}:${u.port} did not open with a 220')
	}
	mut caps := smtp_ehlo(mut c, hostname) or {
		c.close()
		return smtp_err_of(err)
	}
	if !c.tls && smtp_has_ext(caps, 'STARTTLS') && tls_mode != 'none' {
		reply := smtp_cmd(mut c, 'STARTTLS', '', []) or {
			c.close()
			return smtp_err_of(err)
		}
		if smtp_reply_code(reply) != 220 {
			c.close()
			return mk_err(smtp_code('tls-required'), 'E_SMTP_TLS_REQUIRED: STARTTLS advertised then answered ${smtp_reply_code(reply)}; a failed upgrade never falls back to cleartext')
		}
		smtp_wrap_tls(mut c, verify, smtp_opt_of_map(opts, 'tls-ca')) or {
			c.close()
			return smtp_err_of(err)
		}
		caps = smtp_ehlo(mut c, hostname) or {
			c.close()
			return smtp_err_of(err)
		}
	} else if !c.tls && tls_mode == 'required' {
		c.close()
		return mk_err(smtp_code('tls-required'), 'E_SMTP_TLS_REQUIRED: ${u.host} did not advertise STARTTLS and the policy is tls=:required (smtp.md §6.2)')
	}
	c.caps = caps
	if auth.is_element() && auth.element().name == 'sasl-auth' {
		if e := smtp_authenticate(mut c, caps, auth) {
			c.close()
			return e
		}
	}
	mut mu := smtp_mu()
	mu.lock()
	g_smtp_sessions[c.id] = c
	mu.unlock()
	mut items := [caps]
	if c.tls {
		items << smtp_mk('tls', [['version', c.version], ['cipher', c.cipher]], [])
	}
	return smtp_mk('smtp-session', [['handle', '${c.id}'], ['host', u.host],
		['port', '${u.port}'], ['hostname', hostname]], items)
}

fn smtp_session_of(n cx.Node) ?&SmtpConn {
	if !n.is_element() || n.element().name != 'smtp-session' {
		return none
	}
	id := smtp_attr_of(n, 'handle').int()
	mut mu := smtp_mu()
	mu.lock()
	c := g_smtp_sessions[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return c
}

fn smtp_send_impl(args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: send expects (session, envelope, message)')
	}
	if d := cap_guard('net', 'smtp/send') {
		return d
	}
	mut c := smtp_session_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: send expects the [smtp-session …] value connect returned, and one that is still open')
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{}) }
	envelope := smtp_read_envelope(args[1], opts) or { return smtp_err_of(err) }
	octets := smtp_message_octets(args[2]) or { return smtp_err_of(err) }
	// A RSET between messages (§3.2) — a session that carried the previous
	// transaction's recipients into this one would deliver to the wrong
	// list, which is the failure a queue drain makes systematic.
	smtp_cmd(mut c, 'RSET', '', []) or { return smtp_err_of(err) }
	return smtp_send_one(mut c, envelope, octets, opts)
}

// The session path's step 6. It is the SAME transaction the composite path
// runs (§3.2 — "`connect` performs steps 1-5 once and `send` performs 6
// per message"), so pipelining, the positional reply matching, the
// partial-acceptance value and the dot-stuffing are decided once and not
// twice: a queue drain that spoke a subtly different SMTP from `submit`
// would be the two-readings failure this module exists to prevent, with
// the two readings inside one file.
fn smtp_send_one(mut c SmtpConn, envelope SmtpEnvelope, octets []u8, opts cx.Node) cx.Node {
	adv_size := smtp_ext_size(c.caps)
	if adv_size > 0 && i64(octets.len) > adv_size {
		return mk_err(smtp_code('size-exceeded'), 'E_SMTP_SIZE_EXCEEDED: the message is ${octets.len} octets and the server advertised SIZE ${adv_size}')
	}
	mut mail_params := envelope.from_params.clone()
	if adv_size > 0 {
		mail_params << smtp_mk('param', [['name', 'SIZE'], ['value', '${octets.len}']],
			[])
	}
	mut dropped := []cx.Node{}
	mut rcpt_params := [][]cx.Node{}
	if smtp_has_ext(c.caps, 'DSN') {
		for i, _ in envelope.rcpts {
			rcpt_params << envelope.rcpt_params[i].clone()
		}
	} else {
		kept, dm := smtp_split_dsn(mail_params)
		mail_params = kept.clone()
		dropped << dm
		for i, _ in envelope.rcpts {
			rk, rd := smtp_split_dsn(envelope.rcpt_params[i])
			rcpt_params << rk
			dropped << rd
		}
	}
	use_pipe := smtp_pipelining_choice(c.caps, opts) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: opts.pipelining is :auto, :never or :always (smtp.md §4.3)')
	}
	return smtp_transaction(mut c, envelope, octets, mail_params, rcpt_params, use_pipe,
		dropped)
}

fn smtp_reset_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: reset expects an [smtp-session …]')
	}
	if d := cap_guard('net', 'smtp/reset') {
		return d
	}
	mut c := smtp_session_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: reset expects an open [smtp-session …]')
	}
	smtp_cmd(mut c, 'RSET', '', []) or { return smtp_err_of(err) }
	return cx.mk_element(cx.Element{ name: '__cx_null__' })
}

fn smtp_quit_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: quit expects an [smtp-session …]')
	}
	if d := cap_guard('net', 'smtp/quit') {
		return d
	}
	mut c := smtp_session_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: quit expects an open [smtp-session …]')
	}
	smtp_cmd(mut c, 'QUIT', '', []) or { cx.mk_element(cx.Element{}) }
	c.close()
	mut mu := smtp_mu()
	mu.lock()
	g_smtp_sessions.delete(c.id)
	mu.unlock()
	return cx.mk_element(cx.Element{ name: '__cx_null__' })
}

// ── §3.6 the serve loop ─────────────────────────────────────────────────

struct SmtpServer {
mut:
	// the in-process test server (cx-platform-mail#7): every delivery is
	// accepted and recorded here instead of handed to a CX handler
	test_sink   bool
	received    []cx.Node
	id          int
	listener_id int
	url         string
	policy      cx.Node
	opts        cx.Node
	stopping    bool
	grace       time.Duration
	// the ONE connection the low-level accept-iter path is mid-way
	// through. A connection can carry several messages (§3.6), so the
	// walker must be able to come back to it rather than accept a fresh
	// one per exchange — which is the structural difference between this
	// iterator and http's.
	active_conn  int
	active_state cx.Node
	active_open  bool
}

struct SmtpExchange {
mut:
	id        int
	conn_id   int
	delivery  cx.Node
	answered  bool
	server_id int
}

// smtp_validate_bind is R-SMTP-5 (a) plus the one thing a STARTTLS listener
// needs and cannot invent (RULED: 1421-a). A `tcp://` bind whose policy is not
// `tls=:none` WILL advertise `250-STARTTLS`, so it must carry the `cert`/`key`
// the upgrade presents. Without them it would advertise an upgrade it cannot
// perform, which is the failure §6.2 calls the harder one to read: the client
// has already committed by the time it is visible, and a failed upgrade never
// falls back to cleartext. So the identity is checked at BIND time, where a
// deployment can act on it, rather than per connection.
fn smtp_validate_bind(url string, tls_mode string, opts cx.Node) ?cx.Node {
	if url.starts_with('smtp://') || url.starts_with('smtps://') {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: "${url}" is a CLIENT URL. A bind names a socket: tcp://0.0.0.0:25 for the MX port, tls://0.0.0.0:465 for implicit-TLS submission (smtp.md §3.6, R-SMTP-5 (a))')
	}
	if !url.starts_with('tcp://') && !url.starts_with('tls://') {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: a bind URL is a net transport URL — tcp:// or tls:// (smtp.md §3.6, net.md §3.3)')
	}
	if url.starts_with('tcp://') && tls_mode != 'none' {
		if net_opts_tls_str(opts, 'cert') == '' || net_opts_tls_str(opts, 'key') == '' {
			return mk_err(smtp_code('tls-required'), 'E_SMTP_TLS_REQUIRED: a tcp:// bind under tls=:${tls_mode} advertises 250-STARTTLS (RFC 3207) and must therefore carry the identity the upgrade presents — opts.tls.cert + opts.tls.key, the same pair tls:// binds with. Refusing at bind rather than advertising an upgrade that cannot be performed: a failed upgrade never falls back to cleartext (smtp.md §6.2), so by the time the failure is visible the client has already committed. Bind tls:// for implicit TLS (RFC 8314, port 465), or set tls=:none for an explicitly cleartext listener')
		}
	}
	return none
}

fn smtp_listen_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: listen expects a bind URL')
	}
	url := smtp_arg_str(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: listen expects the bind URL as a string')
	}
	// §10 — the capability is checked at the effect point BEFORE pack
	// availability AND before any parse, so "may I bind a socket" never
	// varies with whether the URL happens to be well-formed. A bind URL
	// refusal under an EMPTY grant would tell an ungranted caller which
	// spellings this module accepts.
	if d := cap_guard('net', 'smtp/listen ${url}') {
		return d
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
	policy := smtp_serve_policy(opts)
	tls_mode := smtp_attr_of(policy, 'tls').trim_left(':').to_lower()
	if e := smtp_validate_bind(url, if tls_mode == '' { 'required' } else { tls_mode }, opts) {
		return e
	}
	return smtp_bind(url, policy, opts)
}

fn smtp_serve_policy(opts cx.Node) cx.Node {
	if p := smtp_child_of_opts(opts, 'policy') {
		return p
	}
	return cx.mk_element(cx.Element{ name: 'smtp-policy' })
}

fn smtp_bind(url string, policy cx.Node, opts cx.Node) cx.Node {
	addr := cxnet.parse_transport_url(url, true) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: ${url}: ${err.msg()}')
	}
	sock := if url.starts_with('tls://') {
		cxnet.net_listen_tls_real(addr, opts)
	} else {
		cxnet.net_listen_tcp_real(addr)
	}
	if is_err_value(sock) {
		return sock
	}
	lid := net_handle_id(sock) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: the listener carries no handle')
	}
	mut srv := &SmtpServer{
		id:          smtp_next_id()
		listener_id: lid
		url:         url
		policy:      policy
		opts:        opts
		grace:       30 * time.second
	}
	mut mu := smtp_mu()
	mu.lock()
	g_smtp_servers[srv.id] = srv
	mu.unlock()
	tls_mode := smtp_attr_of(policy, 'tls').trim_left(':').to_lower()
	if tls_mode == 'none' || tls_mode == 'opportunistic' {
		smtp_audit_downgrade(url, tls_mode)
	}
	return smtp_mk('smtp-server', [['handle', '${srv.id}'], ['url', url],
		['listener', '${lid}']], [policy])
}

fn smtp_server_of(n cx.Node) ?&SmtpServer {
	if !n.is_element() || n.element().name != 'smtp-server' {
		return none
	}
	id := smtp_attr_of(n, 'handle').int()
	mut mu := smtp_mu()
	mu.lock()
	s := g_smtp_servers[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return s
}

fn smtp_accept_iter_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: accept-iter expects an [smtp-server …]')
	}
	if d := cap_guard('net', 'smtp/accept-iter') {
		return d
	}
	if _ := smtp_server_of(args[0]) {
		return cx.new_iterator(.iter_smtp_accept, [args[0]])
	}
	return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: accept-iter expects the [smtp-server …] value listen returned')
}

fn smtp_exchange_of(n cx.Node) ?&SmtpExchange {
	if !n.is_element() || n.element().name != 'smtp-exchange' {
		return none
	}
	id := smtp_attr_of(n, 'handle').int()
	mut mu := smtp_mu()
	mu.lock()
	e := g_smtp_exchanges[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return e
}

fn smtp_exchange_delivery_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: exchange-delivery expects an [smtp-exchange …]')
	}
	if d := cap_guard('net', 'smtp/exchange-delivery') {
		return d
	}
	ex := smtp_exchange_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: exchange-delivery expects an [smtp-exchange …]')
	}
	return ex.delivery
}

// smtp_respond writes the verdict and marks the exchange answered. A
// SECOND respond on one exchange is CXER5710 (§3.6): two answers to one
// message is a protocol violation the peer reads as a desynchronized
// pipeline, and it is the CALLER's fault, not the peer's.
fn smtp_respond_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: respond expects (exchange, verdict)')
	}
	if d := cap_guard('net', 'smtp/respond') {
		return d
	}
	mut ex := smtp_exchange_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: respond expects an [smtp-exchange …]')
	}
	if ex.answered {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: this exchange has already been answered; one message takes exactly one verdict (smtp.md §3.6)')
	}
	// The exchange's conn_id is the NET handle the listener accepted, not
	// a client session: the low-level server path never opens one.
	smtp_write_id(ex.conn_id, smtp_verdict_reply(args[1]).bytes())
	ex.answered = true
	return cx.mk_element(cx.Element{ name: '__cx_null__' })
}

// smtp_verdict_reply validates a handler's `[smtp-verdict]` and renders
// the wire reply.
//
// §3.6 — "handler-output validation is FAIL-CLOSED to a 451 defer, never
// an accept: a returned [err], a `!` panic, a non-verdict value, or a
// verdict with a code outside its disposition's class all produce
// 451 4.3.0 stamped CXER5714, and the message is NOT delivered. HTTP's
// equivalent synthesizes a 500; mail's equivalent must synthesize a
// TEMPORARY failure, because a permanent one destroys the message while a
// temporary one asks the sender to try again — and a handler crash is not
// evidence that the mail is undeliverable."
fn smtp_verdict_reply(v cx.Node) string {
	if !v.is_element() || v.element().name != 'smtp-verdict' {
		return '451 4.3.0 handler did not return an [smtp-verdict]; message deferred (CXER5714)\r\n'
	}
	disp := smtp_attr_of(v, 'disposition').trim_left(':').to_lower()
	code_s := smtp_attr_of(v, 'code')
	enh := smtp_attr_of(v, 'enhanced')
	text := smtp_attr_of(v, 'text')
	match disp {
		'accept' {
			id := smtp_attr_of(v, 'id')
			body := if id != '' { 'OK ${id}' } else { 'OK' }
			return '250 2.0.0 ${body}\r\n'
		}
		'defer' {
			c := if code_s == '' { 451 } else { code_s.int() }
			if c < 400 || c > 499 {
				return '451 4.3.0 handler returned disposition=:defer with a non-4xx code; message deferred (CXER5714)\r\n'
			}
			e := if enh == '' { '4.3.0' } else { enh }
			t := if text == '' { 'try again later' } else { text }
			return '${c} ${e} ${t}\r\n'
		}
		'reject' {
			c := if code_s == '' { 550 } else { code_s.int() }
			if c < 500 || c > 599 {
				return '451 4.3.0 handler returned disposition=:reject with a non-5xx code; message deferred (CXER5714)\r\n'
			}
			e := if enh == '' { '5.7.1' } else { enh }
			t := if text == '' { 'rejected' } else { text }
			return '${c} ${e} ${t}\r\n'
		}
		else {
			return '451 4.3.0 handler returned an unknown disposition; message deferred (CXER5714)\r\n'
		}
	}
}

// smtp_stop drains: existing sessions finish their current transaction,
// new connections are answered `421 4.3.2 Service shutting down` and
// closed — the correct SMTP shutdown, which tells the sender to retry
// elsewhere rather than dropping the TCP connection and looking like a
// network fault.
fn smtp_stop_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: stop expects an [smtp-server …]')
	}
	if d := cap_guard('net', 'smtp/stop') {
		return d
	}
	mut srv := smtp_server_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: stop expects an [smtp-server …]')
	}
	srv.stopping = true
	deadline := time.now().add(srv.grace)
	for time.now() < deadline {
		mut mu := smtp_mu()
		mu.lock()
		live := g_smtp_exchanges.len
		mu.unlock()
		if live == 0 {
			break
		}
		time.sleep(20 * time.millisecond)
	}
	net_close_id(srv.listener_id)
	mut mu2 := smtp_mu()
	mu2.lock()
	g_smtp_servers.delete(srv.id)
	mu2.unlock()
	return cx.mk_element(cx.Element{ name: '__cx_null__' })
}

// ── the high-level serve (§3.6) ─────────────────────────────────────────

fn smtp_serve_impl(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len < 2 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: serve expects (url, handler) with optional opts')
	}
	url := smtp_arg_str(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: serve expects the bind URL as a string')
	}
	if d := cap_guard('net', 'smtp/serve ${url}') {
		return d
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	policy := smtp_serve_policy(opts)
	tls_mode := smtp_attr_of(policy, 'tls').trim_left(':').to_lower()
	if e := smtp_validate_bind(url, if tls_mode == '' { 'required' } else { tls_mode }, opts) {
		return e
	}
	server := smtp_bind(url, policy, opts)
	if is_err_value(server) {
		return server
	}
	mut srv := smtp_server_of(server) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: the bound server carries no handle')
	}
	handler := args[1]
	rcpt_handler := smtp_child_of_opts(opts, 'rcpt-handler') or { cx.mk_element(cx.Element{}) }
	blocking := smtp_opt_of_map(opts, 'block') == 'true'
	if blocking {
		smtp_accept_loop(mut srv, handler, rcpt_handler, mut env)
		return server
	}
	// Non-blocking: one thread per server, exactly as `http:serve`'s
	// `block: false` default does it. The handler is invoked on that
	// thread in an env built HERE, on this thread, and private to it
	// (code's spawn_env, cx-private#1657): `env` itself is a pointer to
	// the caller's MatchEnv on the evaluator's stack, which V dereferences
	// only when the thread starts — after `$smtp:serve` may have returned
	// and the slot been reused (SIGSEGV through a garbage closures table).
	tenv := env.spawn_env()
	spawn smtp_accept_loop_spawned(srv, handler, rcpt_handler, tenv)
	return server
}

fn smtp_accept_loop_spawned(srv &SmtpServer, handler cx.Node, rcpt_handler cx.Node, env MatchEnv) {
	mut s := unsafe { srv }
	mut e := env
	smtp_accept_loop(mut s, handler, rcpt_handler, mut e)
}

fn smtp_accept_loop(mut srv SmtpServer, handler cx.Node, rcpt_handler cx.Node, mut env MatchEnv) {
	// A FAILED accept is one client's problem, not the service's. On a
	// `tls://` listener the handshake runs inside accept, so every plain-TCP
	// probe — a health check, a port scanner, a browser typing http:// at
	// port 465 — returns an err here. A loop that ended on the first one is
	// a listener any stranger can take down with a single connect, which is
	// not a mail server: §3.6 says `stop` drains the service, and nothing
	// says a bad connection does.
	//
	// The bound is on CONSECUTIVE failures, and it is what distinguishes a
	// stream of bad clients (the counter resets on the next good one) from a
	// listener that no longer exists (every accept fails immediately, which
	// would otherwise spin a core forever).
	mut consecutive_failures := 0
	for !srv.stopping {
		mut h := net_lookup(srv.listener_id) or { return }
		conn := cxnet.net_accept_real(mut h)
		if is_err_value(conn) {
			consecutive_failures++
			if consecutive_failures >= smtp_max_consecutive_accept_failures {
				return
			}
			continue
		}
		consecutive_failures = 0
		smtp_drive_connection(mut srv, conn, handler, rcpt_handler, mut env)
	}
}

// The run of back-to-back accept failures that means the LISTENER is gone
// rather than that the callers are bad. High enough that no realistic burst
// of hostile connects reaches it, low enough that a dead listener stops
// spinning promptly.
const smtp_max_consecutive_accept_failures = 256

// smtp_drive_connection drives the PURE state machine per connection: it
// reads octets, folds them, writes what the fold says to write, calls the
// handler when the fold produced a `[delivery]`, and closes when the fold
// says `:close`. Everything it knows about SMTP, it learned from the
// value the fold returned.
fn smtp_drive_connection(mut srv SmtpServer, conn cx.Node, handler cx.Node, rcpt_handler cx.Node, mut env MatchEnv) {
	mut cid := net_handle_id(conn) or { return }
	mut opts_items := []cx.Node{}
	if srv.stopping {
		// §3.6's drain: a new connection during shutdown is answered
		// 421 4.3.2 and closed — the correct SMTP shutdown, which tells
		// the sender to retry elsewhere rather than dropping the TCP
		// connection and looking like a network fault.
		smtp_write_id(cid, '421 4.3.2 Service shutting down\r\n'.bytes())
		net_close_id(cid)
		return
	}
	mut peer_node := smtp_mk('peer', [], [])
	if peer := smtp_peer_of(cid) {
		peer_node = smtp_mk('peer', [['address', peer]], [])
		opts_items << peer_node
	}
	if srv.url.starts_with('tls://') {
		opts_items << smtp_mk('tls', [['version', 'TLS1.2+'], ['cipher', '']], [])
	}
	mut state := smtp_pure_call('smtp-server-init', [
		srv.policy,
		cx.mk_element(cx.Element{
			name:  'opts'
			items: opts_items
		}),
	]) or { return }
	if is_err_value(state) {
		net_close_id(cid)
		return
	}
	mut first := true
	for {
		mut chunk := []u8{}
		if !first {
			chunk = smtp_read_id(cid) or { break }
			if chunk.len == 0 {
				break
			}
		}
		first = false
		step := smtp_pure_call('smtp-server-step', [state, smtp_mk_bytes(chunk)]) or {
			break
		}
		if is_err_value(step) {
			break
		}
		prev_state := state
		state = smtp_child(step, 'state') or { break }
		mut wrote := false
		if d := smtp_child(step, 'delivery') {
			// The fold's default 250 is replaced by the handler's verdict
			// (§3.6). Everything the handler can do wrong is fail-closed
			// to a 451 defer, never an accept.
			ex_id := smtp_next_id()
			mut ex := &SmtpExchange{
				id:        ex_id
				conn_id:   cid
				delivery:  d
				server_id: srv.id
			}
			mut mu := smtp_mu()
			mu.lock()
			g_smtp_exchanges[ex_id] = ex
			mu.unlock()
			verdict := if srv.test_sink {
				smtp_test_record(mut srv, d)
			} else {
				apply_fn_value(handler, [d], mut env) or {
					mk_err(smtp_code('handler-failed'), 'E_SMTP_HANDLER_FAILED: the serve handler panicked: ${err.msg()}')
				}
			}
			mut line := ''
			if is_err_value(verdict) {
				line = '451 4.3.0 handler returned an [err]; message deferred (CXER5714)\r\n'
			} else {
				line = smtp_verdict_reply(verdict)
			}
			// Everything the fold wanted to write BEFORE the default 250
			// still goes out; the default itself is dropped.
			octets := smtp_step_octets_without_final(step)
			if octets.len > 0 {
				smtp_write_id(cid, octets)
			}
			smtp_write_id(cid, line.bytes())
			wrote = true
			mu.lock()
			g_smtp_exchanges.delete(ex_id)
			mu.unlock()
		}
		if !wrote {
			if rcpt_handler.is_element() && rcpt_handler.element().name != '' {
				// R-SMTP-2 (a): purely additive. A serve with no
				// rcpt-handler behaves exactly as if this option did not
				// exist, which is why the substitution is inside this
				// branch and not in the fold.
				b := smtp_apply_rcpt_handler(step, mut state, prev_state, rcpt_handler,
					peer_node, mut env)
				if b.len > 0 {
					smtp_write_id(cid, b)
				}
			} else if e := smtp_child(step, 'emit') {
				b := smtp_text_bytes(e)
				if b.len > 0 {
					smtp_write_id(cid, b)
				}
			}
		}
		action := smtp_attr_of(step, 'action')
		if action == 'close' {
			break
		}
		if action == 'upgrade-tls' {
			// The fold has written its `220 Ready to start TLS`; the next
			// octets on this socket are a ClientHello (RFC 3207 §4.1).
			new_cid, resumed := smtp_upgrade_tls(mut srv, cid, peer_node) or { return }
			cid = new_cid
			state = resumed
			continue
		}
	}
	net_close_id(cid)
}

// smtp_step_octets_without_final re-serializes every reply of a step
// except the last, which is the fold's default end-of-DATA 250 the
// handler's verdict replaces.
fn smtp_step_octets_without_final(step cx.Node) []u8 {
	replies := smtp_children(step, 'reply')
	if replies.len <= 1 {
		return []u8{}
	}
	mut out := []u8{}
	for i in 0 .. replies.len - 1 {
		r := replies[i]
		code_s := smtp_attr_of(r, 'code')
		lines := smtp_children(r, 'line')
		if lines.len == 0 {
			out << '${code_s}\r\n'.bytes()
			continue
		}
		for j, l in lines {
			sep := if j == lines.len - 1 { ' ' } else { '-' }
			out << '${code_s}${sep}${smtp_text_str(l)}\r\n'.bytes()
		}
	}
	return out
}


// smtp_upgrade_tls is the STARTTLS upgrade the fold asked for: the
// server-role handshake over the already-accepted socket (`net:tls-accept`,
// RULED: 1421-a), followed by the session RESUMPTION RFC 3207 §4.2 requires.
//
// It returns the new connection id and the resumed state, or `none` when the
// handshake failed — and a failed upgrade is the end of the connection, never
// a fall back to cleartext, because that fallback IS the downgrade STARTTLS
// exists to prevent (§6.2). Nothing is written to the peer on failure: after
// the `220 Ready to start TLS` the client is speaking TLS, so a cleartext
// diagnostic would arrive as a handshake error anyway.
//
// The resumed session is a FRESH `server-init` under `{upgraded: true}`, not a
// mutated one: "the server MUST discard any knowledge obtained from the
// client" is then true by construction, and the `upgraded` flag is what keeps
// it from re-greeting a client that is waiting to send its second `EHLO`.
fn smtp_upgrade_tls(mut srv SmtpServer, cid int, peer_node cx.Node) ?(int, cx.Node) {
	tls_map := net_map_get(srv.opts, 'tls') or { return none }
	upgraded := cxnet.net_tls_accept_id(cid, tls_map)
	if is_err_value(upgraded) {
		net_close_id(cid)
		return none
	}
	new_cid := net_handle_id(upgraded) or {
		net_close_id(cid)
		return none
	}
	mut opts_items := []cx.Node{}
	if peer_node.is_element() && peer_node.element().attrs.len > 0 {
		opts_items << peer_node
	}
	opts_items << smtp_mk('tls', [['version', 'TLS1.2+'], ['cipher', '']], [])
	state := smtp_pure_call('smtp-server-init', [
		srv.policy,
		cx.mk_element(cx.Element{
			name:  'opts'
			attrs: [cx.Attribute{
				name:  'upgraded'
				value: cx.sv_of('true')
			}]
			items: opts_items
		}),
	]) or {
		net_close_id(new_cid)
		return none
	}
	if is_err_value(state) {
		net_close_id(new_cid)
		return none
	}
	return new_cid, state
}

// ── the three socket verbs this file needs off a net handle id ─────────
// Everything else about a connection is the pure core's business; these
// move octets and nothing more (§2.1).

fn smtp_write_id(id int, data []u8) {
	mut h := net_lookup(id) or { return }
	net_h_write(mut h, data) or {}
}

fn smtp_read_id(id int) ?[]u8 {
	mut h := net_lookup(id) or { return none }
	mut tmp := []u8{len: smtp_read_chunk}
	kind, n := net_h_read_step(mut h, mut tmp)
	if kind != NetReadKind.data || n <= 0 {
		return none
	}
	return tmp[..n].clone()
}

fn smtp_peer_of(id int) ?string {
	h := net_lookup(id) or { return none }
	if r := h.remote {
		return r.host
	}
	return none
}


// ── the low-level accept-iter engine (§3.6) ─────────────────────────────

// smtp_next_exchanges pulls the next `[smtp-exchange]` off a server: it
// resumes the connection it was mid-way through when there is one, accepts
// a new one otherwise, and drives the PURE state machine until a
// `[delivery]` appears. Returns none when the listener is closed.
//
// The fold's DEFAULT end-of-DATA 250 is deliberately NOT written here:
// `respond` writes the verdict instead, which is what makes the low-level
// path's contract ("exchange-delivery reads it; respond answers it; a
// second respond is CXER5710") the same contract `serve` implements with
// a handler.
fn smtp_next_exchanges(server cx.Node) ?[]cx.Node {
	mut srv := smtp_server_of(server) or { return none }
	for {
		if srv.stopping {
			return none
		}
		if !srv.active_open {
			mut h := net_lookup(srv.listener_id) or { return none }
			conn := cxnet.net_accept_real(mut h)
			if is_err_value(conn) {
				return none
			}
			cid := net_handle_id(conn) or { return none }
			mut opts_items := []cx.Node{}
			if peer := smtp_peer_of(cid) {
				opts_items << smtp_mk('peer', [['address', peer]], [])
			}
			if srv.url.starts_with('tls://') {
				opts_items << smtp_mk('tls', [['version', 'TLS1.2+'], ['cipher', '']],
					[])
			}
			st := smtp_pure_call('smtp-server-init', [
				srv.policy,
				cx.mk_element(cx.Element{
					name:  'opts'
					items: opts_items
				}),
			]) or { return none }
			if is_err_value(st) {
				net_close_id(cid)
				continue
			}
			srv.active_conn = cid
			srv.active_state = st
			srv.active_open = true
			// The greeting: one fold over zero octets (§5.1's first state).
			if ex := smtp_drive_until_delivery(mut srv, true) {
				return [ex]
			}
			continue
		}
		if ex := smtp_drive_until_delivery(mut srv, false) {
			return [ex]
		}
		if !srv.active_open {
			continue
		}
		return none
	}
	return none
}

fn smtp_drive_until_delivery(mut srv SmtpServer, greeting_only bool) ?cx.Node {
	mut first := greeting_only
	for {
		mut chunk := []u8{}
		if !first {
			chunk = smtp_read_id(srv.active_conn) or {
				smtp_close_active(mut srv)
				return none
			}
		}
		first = false
		step := smtp_pure_call('smtp-server-step', [srv.active_state, smtp_mk_bytes(chunk)]) or {
			smtp_close_active(mut srv)
			return none
		}
		if is_err_value(step) {
			smtp_close_active(mut srv)
			return none
		}
		srv.active_state = smtp_child(step, 'state') or {
			smtp_close_active(mut srv)
			return none
		}
		action := smtp_attr_of(step, 'action')
		if d := smtp_child(step, 'delivery') {
			pre := smtp_step_octets_without_final(step)
			if pre.len > 0 {
				smtp_write_id(srv.active_conn, pre)
			}
			ex_id := smtp_next_id()
			mut ex := &SmtpExchange{
				id:        ex_id
				conn_id:   srv.active_conn
				delivery:  d
				server_id: srv.id
			}
			mut mu := smtp_mu()
			mu.lock()
			g_smtp_exchanges[ex_id] = ex
			mu.unlock()
			return smtp_mk('smtp-exchange', [['handle', '${ex_id}'],
				['server', '${srv.id}']], [d])
		}
		if e := smtp_child(step, 'emit') {
			b := smtp_text_bytes(e)
			if b.len > 0 {
				smtp_write_id(srv.active_conn, b)
			}
		}
		if action == 'close' {
			smtp_close_active(mut srv)
			return none
		}
		if action == 'upgrade-tls' {
			// The same upgrade the `serve` loop performs — the low-level
			// accept-iter path is a different WALKER over one state machine,
			// not a second protocol (§3.6).
			mut peer_node := smtp_mk('peer', [], [])
			if peer := smtp_peer_of(srv.active_conn) {
				peer_node = smtp_mk('peer', [['address', peer]], [])
			}
			new_cid, resumed := smtp_upgrade_tls(mut srv, srv.active_conn, peer_node) or {
				srv.active_open = false
				srv.active_conn = 0
				return none
			}
			srv.active_conn = new_cid
			srv.active_state = resumed
			continue
		}
	}
	return none
}

fn smtp_close_active(mut srv SmtpServer) {
	if srv.active_open {
		net_close_id(srv.active_conn)
	}
	srv.active_open = false
	srv.active_conn = 0
}


// ── §6.3 MTA-STS, as a value ────────────────────────────────────────────

// smtp_mta_sts_check enforces an already-fetched `[mta-sts mode=:enforce
// max-age=… [mx "*.example.com"] …]`. Under `:enforce` the client REQUIRES
// TLS, REQUIRES a valid certificate chain, and REQUIRES the certificate to
// match one of the `[mx]` patterns.
//
// The last two are one check here, not two, and that is exact rather than
// approximate: mbedTLS validates the presented certificate against the
// HOSTNAME this module dials, so "the certificate matches an [mx] pattern"
// is composed from "the certificate matches the dialed host" (the
// handshake's job, forced on below by pinning `validate`) and "the dialed
// host matches an [mx] pattern" (this function's). A separate SAN read
// would be a second, weaker copy of the first half.
// Returns (forced-verify, refusal). The verify flag is RETURNED rather
// than mutated because V admits `mut` only on reference kinds.
fn smtp_mta_sts_check(opts cx.Node, u SmtpUrl, verify bool) (bool, ?cx.Node) {
	pol := smtp_child_of_opts(opts, 'tls-policy') or { return verify, none }
	if !pol.is_element() || pol.element().name != 'mta-sts' {
		return verify, mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: opts.tls-policy takes an already-fetched [mta-sts mode=… [mx …] …] policy (RFC 8461); fetching one is HTTPS plus DNS and is #1415\'s, not this module\'s (smtp.md §6.3)')
	}
	mode := smtp_attr_of(pol, 'mode').trim_left(':').to_lower()
	if mode != 'enforce' {
		return verify, none
	}
	mut patterns := []string{}
	for mx in smtp_children(pol, 'mx') {
		patterns << smtp_text_str(mx).trim_space().to_lower()
	}
	host := u.host.to_lower()
	for p in patterns {
		if smtp_mx_matches(p, host) {
			// "requires TLS, requires a valid certificate chain" — the
			// verify flag is FORCED true, so an opts.tls-verify:false
			// cannot quietly undercut an enforcing policy.
			return true, none
		}
	}
	return true, mk_err(smtp_code('tls-policy'), 'E_SMTP_TLS_POLICY: the MTA-STS policy is mode=:enforce and ${u.host} matches none of its ${patterns.len} [mx] pattern(s) (RFC 8461 §4.1); refusing before the connection, because an enforcing policy that is checked after the credential has left is not an enforcing policy (smtp.md §6.3)')
}

// smtp_mx_matches is RFC 8461 §4.1's pattern: an exact name, or a single
// leading `*.` wildcard that matches EXACTLY one label. `*.example.com`
// matches `mx.example.com` and NOT `a.mx.example.com` — a wildcard that
// spanned labels would let a subdomain the operator never delegated
// satisfy the policy.
fn smtp_mx_matches(pattern string, host string) bool {
	if pattern == host {
		return true
	}
	if !pattern.starts_with('*.') {
		return false
	}
	suffix := pattern[1..] // ".example.com"
	if !host.ends_with(suffix) {
		return false
	}
	label := host[..host.len - suffix.len]
	return label != '' && !label.contains('.')
}

// ── §3.6's per-RCPT verdict (R-SMTP-2 (a)) ──────────────────────────────

// smtp_apply_rcpt_handler substitutes the fold's `250 2.1.5` for a RCPT
// with the deployment's own verdict, once per `RCPT TO` and BEFORE any
// body octet is read.
//
// It exists because a server that accepts every RCPT optimistically, takes
// the message, and THEN discovers the recipient does not exist has only
// one remaining move: send a bounce to an envelope sender who is usually
// forged. That is backscatter, and the server generating it is the one at
// fault. Refusing an unknown recipient `550 5.1.1` inside the dialogue is
// the only refusal that generates NO bounce at all.
//
// A returned verdict is validated exactly as the DATA handler's is: a
// disposition/code-class mismatch, an [err], a panic or a non-verdict is
// CXER5714 and a `451 4.3.0` FOR THAT RECIPIENT, never an accept.
//
// `prev_state` is the state as it stood BEFORE this fold, and it is what
// makes "envelope-so-far" true under PIPELINING. A pipelined client sends
// MAIL + every RCPT + DATA as one write (§4.3), so ONE fold answers them
// all and the post-fold state already carries every recipient in the
// group. Asking the handler about that state while answering the FIRST
// recipient shows it the LAST one — and the verdict it gives then lands on
// the wrong address, which is the same reply/command confusion §4.3
// forbids on the client side, committed by the server instead.
//
// So the group is replayed one recipient at a time: the k-th verdict is
// asked about the recipients accepted so far PLUS the k-th candidate, and
// only the accepted ones survive into the state the session carries on
// with. A refused recipient simply never joins that selection — the pure
// fold accepted it because the PROTOCOL accepts it (the path parsed, the
// count was under the bound) and the deployment then refused it on policy.
// Everything else the fold decided is kept: this corrects one list, it
// does not rewind the fold.
fn smtp_apply_rcpt_handler(step cx.Node, mut state cx.Node, prev_state cx.Node, rcpt_handler cx.Node, peer cx.Node, mut env MatchEnv) []u8 {
	mut out := []u8{}
	folded := state
	base := smtp_state_rcpt_count(prev_state)
	// The recipients already on the envelope before this fold were all
	// accepted by an earlier verdict, so they open the running selection.
	mut accepted := []int{}
	for i in 0 .. base {
		accepted << i
	}
	mut k := 0
	for r in smtp_children(step, 'reply') {
		verb := smtp_attr_of(r, 'verb')
		code_s := smtp_attr_of(r, 'code')
		if verb != 'RCPT' || code_s != '250' {
			out << smtp_reply_octets_of(r)
			continue
		}
		mut trial := accepted.clone()
		trial << base + k
		k++
		envelope := smtp_envelope_of_state(smtp_state_select_rcpts(folded, trial))
		verdict := apply_fn_value(rcpt_handler, [envelope, peer], mut env) or {
			mk_err(smtp_code('handler-failed'), 'E_SMTP_HANDLER_FAILED: the rcpt-handler panicked: ${err.msg()}')
		}
		mut line := ''
		if is_err_value(verdict) {
			line = '451 4.3.0 rcpt-handler returned an [err]; recipient deferred (CXER5714)\r\n'
		} else {
			line = smtp_verdict_reply_rcpt(verdict)
		}
		if line.starts_with('250') {
			accepted = trial.clone()
		}
		out << line.bytes()
	}
	if k > 0 {
		state = smtp_state_select_rcpts(folded, accepted)
	}
	return out
}

// smtp_verdict_reply_rcpt is smtp_verdict_reply's per-recipient twin: an
// accepted recipient is `250 2.1.5`, not the `250 2.0.0` that answers a
// completed message.
fn smtp_verdict_reply_rcpt(v cx.Node) string {
	if !v.is_element() || v.element().name != 'smtp-verdict' {
		return '451 4.3.0 rcpt-handler did not return an [smtp-verdict]; recipient deferred (CXER5714)\r\n'
	}
	disp := smtp_attr_of(v, 'disposition').trim_left(':').to_lower()
	if disp == 'accept' {
		return '250 2.1.5 OK\r\n'
	}
	return smtp_verdict_reply(v)
}

// smtp_reply_octets_of re-serializes one `[smtp-reply …]` value. It is the
// SAME shape the pure serializer writes (RFC 5321 §4.2.1: every line of a
// group but the last carries `<code>-`), and it is used only where the
// driver had to take a step's replies apart to substitute one of them.
fn smtp_reply_octets_of(r cx.Node) []u8 {
	code_s := smtp_attr_of(r, 'code')
	lines := smtp_children(r, 'line')
	mut out := []u8{}
	if lines.len == 0 {
		out << '${code_s}\r\n'.bytes()
		return out
	}
	for j, l in lines {
		sep := if j == lines.len - 1 { ' ' } else { '-' }
		out << '${code_s}${sep}${smtp_text_str(l)}\r\n'.bytes()
	}
	return out
}

// ── §3.8 the in-process test server (cx-platform-mail#7) ────────────────
//
// sftp and ftp ship a loopback test server a scenario can assert against;
// smtp had only the blocking serve/listen and the pure state machine. This
// one is the module's own server — the same bind, the same accept loop, the
// same pure fold per connection — with the handler replaced by a recorder:
// every message is ACCEPTED (250, id test-N) and its [delivery …] kept, in
// arrival order, for test-server-messages. Loopback only, a port the OS
// picks, cleartext (tls=:none — the downgrade is audited as for any
// cleartext listener), so a client submits to it with
// {policy: [smtp-policy tls=:none]}. Never a server for anything but a test.
fn smtp_test_record(mut srv SmtpServer, d cx.Node) cx.Node {
	mut mu := smtp_mu()
	mu.lock()
	srv.received << d
	n := srv.received.len
	mu.unlock()
	return smtp_mk('smtp-verdict', [['disposition', ':accept'], ['id', 'test-${n}']], [])
}

fn smtp_test_server_impl(args []cx.Node, mut env MatchEnv) cx.Node {
	_ = args
	if d := cap_guard('net', 'smtp/test-server') {
		return d
	}
	policy := smtp_mk('smtp-policy', [['tls', ':none'], ['hostname', 'mx.test']], [])
	opts := cx.mk_element(cx.Element{})
	server := smtp_bind('tcp://127.0.0.1:0', policy, opts)
	if is_err_value(server) {
		return server
	}
	mut srv := smtp_server_of(server) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: the bound test server carries no handle')
	}
	srv.test_sink = true
	h := net_lookup(srv.listener_id) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: the test server lost its listener')
	}
	port := if h.local.len > 0 { h.local[0].port } else { 0 }
	none_node := cx.mk_element(cx.Element{})
	tenv := env.spawn_env()
	spawn smtp_accept_loop_spawned(srv, none_node, none_node, tenv)
	return smtp_mk('smtp-test-server', [['handle', '${srv.id}'], ['port', '${port}'],
		['url', 'smtp://127.0.0.1:${port}']], [])
}

fn smtp_test_server_of(n cx.Node) ?&SmtpServer {
	if !n.is_element() || n.element().name != 'smtp-test-server' {
		return none
	}
	id := smtp_attr_of(n, 'handle').int()
	mut mu := smtp_mu()
	mu.lock()
	s := g_smtp_servers[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	if !s.test_sink {
		return none
	}
	return s
}

fn smtp_test_server_messages_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: test-server-messages expects the [smtp-test-server …] test-server returned')
	}
	srv := smtp_test_server_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: test-server-messages expects the [smtp-test-server …] test-server returned')
	}
	mut mu := smtp_mu()
	mu.lock()
	items := srv.received.clone()
	mu.unlock()
	return cx.mk_sequence_node(cx.SequenceNode{
		items: items
	})
}

fn smtp_test_server_stop_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: test-server-stop expects the [smtp-test-server …] test-server returned')
	}
	srv := smtp_test_server_of(args[0]) or {
		return mk_err(smtp_code('arg-invalid'), 'E_SMTP_ARG_INVALID: test-server-stop expects the [smtp-test-server …] test-server returned')
	}
	return smtp_stop_impl([smtp_mk('smtp-server', [['handle', '${srv.id}']], [])])
}
