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
	effects_trace_note,
	net_close_id,
	net_err_is_timeout,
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

// stdlib_imap_wire.v — the IMPURE half of cx-platform/imap
// (spec/03-approved/platform/imap.md §3.1, §3.3, §3.4, §3.7; RULED:
// 1085-a, 1085-b — #1085).
//
// This file does NOTHING but move octets between the pure core
// (stdlib_imap.v + stdlib_imap_server.v, beside this file) and `net` (§2.1). Every
// decision about meaning — where a response ends, what it says, whether a
// command is well-formed, which bound was hit — is made over there and
// reached through the seam `imap_pure_call`, `imap_parse_one_response` and
// `imap_render_client_command` expose, so the driver has no way to parse a
// response or render a command of its own and #1417's two-process lane
// measures a real agreement rather than two copies of one author's
// reading.
//
// ── Server-side STARTTLS, and where each half of it lives ───────────────
// §3.7 lets a `tcp://` bind carry `opts.tls` with `cert`/`key` for
// `STARTTLS`. Every decision in that exchange is the PURE core's — whether
// `CAPABILITY` advertises it, whether the command is accepted, the refusal
// of octets pipelined across the handshake (CVE-2011-0411), the state this
// session must forget. This file performs exactly two things the pure core
// cannot: it hands the socket to `net:tls-accept` (the server-role handshake
// over an already-accepted socket, RULED: 1421-a), and it RESUMES the
// session with a fresh `server-init` under `{upgraded: true}` — which is how
// RFC 9051 §6.2.1's "the server MUST discard any knowledge obtained from the
// client" is implemented, by construction rather than by remembering to
// forget.
//
// A `tcp://` bind under a policy that is not `tls=:none` must carry the
// `cert`/`key` the upgrade presents, and `listen`/`serve` refuse it at bind
// time when it does not: an advertised upgrade that cannot be performed is
// the failure §6.2 calls the harder one to read, because a failed upgrade
// never falls back to cleartext and the client has already committed by
// then. `tls://` implicit TLS (RFC 8314, port 993) is unaffected, and so is
// every cleartext path under an explicit `tls=:none`.

const imap_io_timeout = 5 * time.minute

// One TLS plaintext record (mbedTLS's `MBEDTLS_SSL_IN_CONTENT_LEN`), and
// that size is load-bearing on the SERVED side rather than a tuning knob:
// `imap_read_window` bounds §3.7's budget with a select() on the RAW
// socket, and a read buffer SMALLER than a record would leave decrypted
// octets parked inside the TLS context with nothing left in the kernel
// buffer for select() to see — a complete command sitting in memory while
// the budget it already satisfied runs out. A buffer the size of a whole
// record drains every record it is handed, so "nothing readable" means
// nothing arrived.
const imap_read_chunk = 16384
const imap_max_response_bytes = 64 * 1024 * 1024

// RFC 2177 §3 advises a client re-issue its IDLE at least every 29
// minutes; 25 leaves room for a slow round trip on a loaded link.
const imap_idle_refresh = 25 * time.minute

// ── the handle tables ───────────────────────────────────────────────────
// §7.1 — "no callbacks, no registries, no module-level state, no
// connection pool" is a statement about the VALUE surface: every verb
// takes values and returns values. A live socket is not a value, so the
// handle it is reached through is an integer on a value and the socket
// itself lives here, exactly as `net`, `http` and `smtp` do it.

__global (
	g_imap_sessions    map[int]&ImapConn
	g_imap_servers     map[int]&ImapServer
	g_imap_exchanges   map[int]&ImapExchange
	g_imap_pulls       map[int]&ImapPull
	g_imap_mu          &sync.Mutex
	g_imap_mu_ready    bool
	g_imap_next_handle int
)

fn imap_mu() &sync.Mutex {
	if !g_imap_mu_ready {
		g_imap_mu = sync.new_mutex()
		g_imap_mu_ready = true
	}
	return g_imap_mu
}

fn imap_next_id() int {
	mut mu := imap_mu()
	mu.lock()
	g_imap_next_handle++
	id := g_imap_next_handle
	mu.unlock()
	return id
}

// ── one client connection ───────────────────────────────────────────────

struct ImapConn {
mut:
	id       int
	tcp      &net.TcpConn     = unsafe { nil }
	ssl      &mbedtls.SSLConn = unsafe { nil }
	tls      bool
	version  string
	host     string
	rbuf     []u8
	caps     cx.Node
	tag_n    int
	mailbox  string
	uidvalid string
	closed   bool
}

fn (mut c ImapConn) write_all(data []u8) ! {
	if c.tls {
		c.ssl.write(data)!
	} else {
		c.tcp.write(data)!
	}
}

fn (mut c ImapConn) read_some(mut buf []u8) !int {
	if c.tls {
		return c.ssl.read(mut buf)!
	}
	return c.tcp.read(mut buf)!
}

// set_read_window bounds the NEXT client read. `idle` needs it: the
// re-issue check cannot fire while the loop is parked in a five-minute
// socket read, so the read is bounded by what is left of the period and a
// lapse is a loop, not a failure (§3.4, #1426 item 3).
fn (mut c ImapConn) set_read_window(d time.Duration) {
	w := if d < time.millisecond { time.millisecond } else { d }
	if c.tls && c.ssl != unsafe { nil } {
		c.ssl.set_read_timeout(w)
		return
	}
	if c.tcp != unsafe { nil } {
		c.tcp.set_read_timeout(w)
	}
}

// imap_read_lapsed tells a bounded read that ran out of time from a peer
// that hung up. The two transports word it differently — mbedTLS says "did
// not receive any data within", V's net says "timed out" — and reading
// them as one close is how an `idle` that should have re-issued ended the
// iterator instead.
fn imap_read_lapsed(e IError) bool {
	m := e.msg()
	return m.contains('did not receive any data within') || m.contains('timed out')
}

fn (mut c ImapConn) close() {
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

// next_tag is §4's DETERMINISTIC counter. A random tag buys nothing — the
// connection is already a private channel — and costs reproducibility in
// every fixture and every #1417 transcript.
fn (mut c ImapConn) next_tag() string {
	c.tag_n++
	return 'A' + '${c.tag_n:04d}'
}

// read_response refills from the socket until the PURE parser says one
// complete response is in hand. The driver never decides where a response
// ends: that is a grammar question, literals included, and it belongs in
// the codec.
fn (mut c ImapConn) read_response() !cx.Node {
	for {
		r, consumed, have := imap_parse_one_response(c.rbuf)
		if have {
			if consumed > 0 && consumed <= c.rbuf.len {
				c.rbuf = c.rbuf[consumed..].clone()
			} else {
				c.rbuf = []u8{}
			}
			if is_err_value(r) {
				return error('${imap_attr_of(r, 'code')}|${imap_attr_of(r, 'message')}')
			}
			return r
		}
		if c.rbuf.len > imap_max_response_bytes {
			return error('${imap_code('size')}|E_IMAP_SIZE_EXCEEDED: a single response exceeded ${imap_max_response_bytes} octets without terminating')
		}
		mut tmp := []u8{len: imap_read_chunk}
		n := c.read_some(mut tmp) or {
			return error('${imap_code('connection-lost')}|E_IMAP_CONNECTION_LOST: the connection closed mid-command: ${err.msg()}')
		}
		if n <= 0 {
			return error('${imap_code('connection-lost')}|E_IMAP_CONNECTION_LOST: the connection closed mid-command')
		}
		c.rbuf << tmp[..n]
	}
	return error('unreachable')
}

// ── dispatch ────────────────────────────────────────────────────────────

const imap_wire_gated_prims = ['imap-connect', 'imap-logout', 'imap-list', 'imap-select',
	'imap-unselect', 'imap-status', 'imap-create', 'imap-delete', 'imap-rename', 'imap-subscribe',
	'imap-fetch', 'imap-search', 'imap-store', 'imap-copy', 'imap-move', 'imap-expunge',
	'imap-append', 'imap-sync', 'imap-idle', 'imap-noop', 'imap-serve', 'imap-listen',
	'imap-accept-iter', 'imap-exchange-op', 'imap-respond', 'imap-notify', 'imap-stop']

// The dispatcher is named `…_ring2_builtin` rather than
// `…_stdlib_builtin` — the shape `iowatch_stdlib_builtin` already uses, and
// a deliberate difference from `smtp_wire_stdlib_builtin`.
// `scripts/stdlib_catalog_gate.cx` derives its DISPATCH_SET from every
// `([a-z0-9_]+)_stdlib_builtin` occurrence and then folds the known
// two-halves modules (`http_client`/`http_serve` → `http`,
// `smtp_wire` → `smtp`) back onto one catalog name. A third fold row would
// be a `scripts/*` edit, and `scripts/test_changed.sh` collapses ANY
// `scripts/*` change to the full lane union — so the same invariant is
// bought here by a name the gate's regex does not see at all, exactly as
// `io`'s Ring-2 arm does. The Ring-1 `imap_stdlib_builtin` is what puts
// `imap` in DISPATCH_SET, and it is the honest half to be counted: this
// file dispatches no name the pure module does not already own.
fn imap_wire_ring2_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('imap-') {
		return none
	}
	match name {
		'imap-connect' { return imap_connect_impl(args) }
		'imap-logout' { return imap_logout_impl(args) }
		'imap-list' { return imap_list_impl(args) }
		'imap-select' { return imap_select_impl(args) }
		'imap-unselect' { return imap_unselect_impl(args) }
		'imap-status' { return imap_status_impl(args) }
		'imap-create' { return imap_simple_mailbox_impl(args, 'CREATE') }
		'imap-delete' { return imap_simple_mailbox_impl(args, 'DELETE') }
		'imap-rename' { return imap_rename_impl(args) }
		'imap-subscribe' { return imap_subscribe_impl(args) }
		'imap-fetch' { return imap_fetch_impl(args) }
		'imap-search' { return imap_search_impl(args) }
		'imap-store' { return imap_store_impl(args) }
		'imap-copy' { return imap_copy_move_impl(args, 'COPY') }
		'imap-move' { return imap_copy_move_impl(args, 'MOVE') }
		'imap-expunge' { return imap_expunge_impl(args) }
		'imap-append' { return imap_append_impl(args) }
		'imap-sync' { return imap_sync_impl(args) }
		'imap-idle' { return imap_idle_impl(args) }
		'imap-noop' { return imap_noop_impl(args) }
		'imap-listen' { return imap_listen_impl(args) }
		'imap-accept-iter' { return imap_accept_iter_impl(args) }
		'imap-exchange-op' { return imap_exchange_op_impl(args) }
		'imap-respond' { return imap_respond_impl(args) }
		'imap-notify' { return imap_notify_impl(args) }
		'imap-stop' { return imap_stop_impl(args) }
		else { return none }
	}
}

// imap-serve is env-aware: it invokes a CX callable per store operation,
// which needs the evaluator's environment. The same seam `authz-commit`,
// `flow-perform` and `smtp-serve` use.
pub fn imap_wire_ring2_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	match name {
		'imap-serve' { return imap_serve_impl(args, mut env) }
		else { return none }
	}
}

// ── §6.1 the client URL ─────────────────────────────────────────────────

struct ImapUrl {
	scheme   string
	host     string
	port     int
	implicit bool
}

// R-SMTP-5 (a), which imap.md §6.1 adopts: the client takes `imap://` and
// `imaps://` and NOTHING else. A `tcp://` or `tls://` URL names a SOCKET
// and belongs on a bind.
fn imap_parse_client_url(url string) !ImapUrl {
	sep := url.index('://') or {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: "${url}" has no scheme; a client URL is imap://host[:port] or imaps://host[:port] (imap.md §6.1)')
	}
	scheme := url[..sep].to_lower()
	rest := url[sep + 3..]
	if scheme !in ['imap', 'imaps'] {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: scheme "${scheme}://" is not a client scheme. A CLIENT URL names a service (imap://, imaps://) and a BIND URL names a socket (tcp://, tls://); handing one to the other is R-SMTP-5 (a)\'s refusal, which imap.md §6.1 adopts')
	}
	mut host := rest
	mut port := if scheme == 'imaps' { 993 } else { 143 }
	if idx := rest.last_index(':') {
		if !rest.contains(']') || idx > rest.index(']') or { -1 } {
			host = rest[..idx]
			port = rest[idx + 1..].int()
		}
	}
	host = host.trim('[]')
	if host == '' {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: "${url}" names no host')
	}
	if port <= 0 || port > 65535 {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: "${url}" names no usable port')
	}
	return ImapUrl{
		scheme:   scheme
		host:     host
		port:     port
		implicit: scheme == 'imaps'
	}
}

fn imap_err_of(e IError) cx.Node {
	msg := e.msg()
	idx := msg.index('|') or { return mk_err(imap_code('arg-invalid'), msg) }
	return mk_err(msg[..idx], msg[idx + 1..])
}

fn imap_arg_str(n cx.Node) ?string {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value()
		}
	}
	return none
}

fn imap_bytes_of(n cx.Node) []u8 {
	if n.is_scalar_node() {
		v := n.scalar_value()
		if v.is_string() {
			return code.scalar_octets(n, v)
		}
	}
	return imap_text_of(n).bytes()
}

// ── dialing ─────────────────────────────────────────────────────────────

fn imap_dial(u ImapUrl, tls_verify bool, ca string) !&ImapConn {
	// every §4.5-admitted candidate, dialled as net.md §4.4's Happy Eyeballs
	// does; the one that connects is pinned (cx-platform-mail#2).
	cands, derr := net_ssrf_check_all(u.host, u.port)
	if _ := derr {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: ${u.host}:${u.port} is forbidden or ungranted for this process (net.md §4.5) — a bare --allow-net does not reach loopback or a private range, so an internal IMAP server needs the grant scoped to it (imap.md §10)')
	}
	mut tcp, _ := net_dial_tcp_candidates(cands, u.port) or {
		return error('cx-err:CXER4500|E_NET_CONNECT_FAILED: ${u.host}:${u.port}: ${err.msg()}')
	}
	tcp.set_read_timeout(imap_io_timeout)
	tcp.set_write_timeout(imap_io_timeout)
	mut c := &ImapConn{
		id:   imap_next_id()
		tcp:  tcp
		host: u.host
	}
	if u.implicit {
		imap_wrap_tls(mut c, tls_verify, ca) or {
			c.close()
			return err
		}
	}
	return c
}

// imap_wrap_tls upgrades an open connection. `min_tls_version` is pinned
// at TLS 1.2 because net.md §3.6 makes "1.0"/"1.1" inexpressible and
// imap.md §6.2 inherits that rather than re-deciding it.
fn imap_wrap_tls(mut c ImapConn, verify bool, ca string) ! {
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
		return error('${imap_code('tls-required')}|E_IMAP_TLS_REQUIRED: the TLS handshake with ${c.host} failed (${err.msg()}); a FAILED upgrade never falls back to cleartext, because that fallback IS the downgrade (imap.md §6.2)')
	}
	c.ssl = ssl
	c.tls = true
	c.version = 'TLS1.2+'
}

// §6.2's loud opt-out rides the effects-trace witness channel under an
// `audit:` prefix — RULED: 1085-c-2's answer, carried over from `smtp`.
// The prefix is deliberately not a capability name, so it can never be
// read as a charge against the capability mirror. The audit sink proper
// is #1422.
fn imap_audit_downgrade(where string, setting string) {
	effects_trace_note('audit', 'imap/tls-${setting}: ${where} — TLS is not required on this ${if where.starts_with('tcp')
		|| where.starts_with('tls') {
		'bind'
	} else {
		'session'
	}} (imap.md §6.2)')
}

// ── the command round trip ──────────────────────────────────────────────

struct ImapExchangeResult {
mut:
	tagged   cx.Node
	untagged []cx.Node
}

// imap_cmd writes one command through the PURE renderer and reads
// responses until the TAGGED one whose tag matches. §5.2: untagged data is
// not a response to anything, and only the tagged line completes a
// command — so a forged untagged `OK [CAPABILITY …]` cannot complete one.
fn imap_cmd(mut c ImapConn, verb string, args cx.Node, opts cx.Node) !ImapExchangeResult {
	tag := c.next_tag()
	octets := imap_render_client_command(tag, verb, args, opts, c.caps) or { return err }
	c.write_all(octets) or {
		return error('${imap_code('connection-lost')}|E_IMAP_CONNECTION_LOST: writing ${verb}: ${err.msg()}')
	}
	mut res := ImapExchangeResult{}
	for {
		r := c.read_response()!
		rt := imap_attr_of(r, 'tag')
		if rt == '*' || rt == '+' {
			res.untagged << r
			continue
		}
		if rt != tag {
			// §5.2's tag-confusion class: a tagged response whose tag this
			// session never sent, or has already completed, is a response
			// mis-attributed to the wrong command — a NO read as an OK.
			return error('${imap_code('tag')}|E_IMAP_TAG_INVALID: the server answered with tag ${rt} where ${tag} was outstanding; only the matching tagged line completes a command (imap.md §5.2)')
		}
		status := imap_attr_of(r, 'status')
		if status != 'ok' {
			mut txt := ''
			if t := imap_child(r, 'text') {
				txt = imap_text_of(t)
			}
			return error('${imap_code('refused')}|E_IMAP_REFUSED: the server answered ${status.to_upper()} to ${verb}${if imap_attr_of(r,
				'code') != '' {
				' [' + imap_attr_of(r, 'code').to_upper() + ']'
			} else {
				''
			}}: ${txt}')
		}
		res.tagged = r
		return res
	}
	return error('unreachable')
}

fn imap_args(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'args'
		items: items
	})
}

// ── §3.1 connect ────────────────────────────────────────────────────────

fn imap_connect_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: connect expects (url, auth) with optional opts. $auth is REQUIRED: IMAP has no unauthenticated path, so a connect with no credential would be a session with nothing it may do (imap.md §3.1)')
	}
	url := imap_arg_str(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: connect expects the service URL as a string')
	}
	// §10 — the capability is checked at the effect point and BEFORE pack
	// availability and before any parse, so "may I reach the network" never
	// varies with which packs a build includes.
	if d := cap_guard('net', 'imap/connect ${url}') {
		return d
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	u := imap_parse_client_url(url) or { return imap_err_of(err) }
	auth := mail_sasl_unseal(args[1])
	if !auth.is_element() || auth.element().name != 'sasl-auth' {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: connect expects a [sasl-auth …] credential (sasl.md §2); this module defines no authentication element of its own (imap.md §3.2)')
	}
	tls_mode := imap_opts_tls_mode(opts)
	if tls_mode != 'required' {
		imap_audit_downgrade(url, tls_mode)
	}
	verify := imap_opt_of_map(opts, 'tls-verify') != 'false'
	mut c := imap_dial(u, verify, imap_opt_of_map(opts, 'tls-ca')) or { return imap_err_of(err) }
	res := imap_dialogue(mut c, u, auth, opts, tls_mode)
	if is_err_value(res) {
		c.close()
		return res
	}
	mut mu := imap_mu()
	mu.lock()
	g_imap_sessions[c.id] = c
	mu.unlock()
	return res
}

fn imap_opts_tls_mode(opts cx.Node) string {
	if p := imap_child_of_opts(opts, 'policy') {
		m := imap_attr_of(p, 'tls').trim_left(':').to_lower()
		if m != '' {
			return m
		}
	}
	m := imap_opt_of_map(opts, 'tls').trim_left(':').to_lower()
	if m != '' {
		return m
	}
	return 'required'
}

// imap_dialogue is §3.1's six steps, in order and with nothing skippable.
fn imap_dialogue(mut c ImapConn, u ImapUrl, auth cx.Node, opts cx.Node, tls_mode string) cx.Node {
	// step 2 — the greeting.
	greeting := c.read_response() or { return imap_err_of(err) }
	status := imap_attr_of(greeting, 'status')
	if status == 'bye' {
		return mk_err(imap_code('greeting'), 'E_IMAP_GREETING_INVALID: ${u.host}:${u.port} opened with `* BYE` — the server is refusing the connection, which is surfaced verbatim rather than retried (imap.md §3.1 step 2)')
	}
	if status == 'preauth' && !c.tls {
		return mk_err(imap_code('greeting'), 'E_IMAP_GREETING_INVALID: a `* PREAUTH` greeting on an UNPROTECTED connection is an authentication the client never performed, and is refused (imap.md §3.1 step 2)')
	}
	if status != 'ok' && status != 'preauth' {
		return mk_err(imap_code('greeting'), 'E_IMAP_GREETING_INVALID: the greeting is neither OK nor PREAUTH nor BYE')
	}
	if caps := imap_child(greeting, 'imap-caps') {
		c.caps = caps
	}
	// step 3 — CAPABILITY, unless the greeting carried the code.
	if !c.caps.is_element() {
		if e := imap_refresh_caps(mut c) {
			return e
		}
	}
	// step 4 — STARTTLS and a SECOND CAPABILITY (§6.2).
	if !c.tls {
		advertised := imap_caps_supports(c.caps, 'STARTTLS')
		if !advertised {
			if tls_mode == 'required' {
				return mk_err(imap_code('tls-required'), 'E_IMAP_TLS_REQUIRED: ${u.host}:${u.port} did not advertise STARTTLS and the policy is tls=:required. Refusing BEFORE any credential leaves — the stripping attack works by deleting exactly that line from the CAPABILITY response, so refusing its absence IS the defense (imap.md §6.2)')
			}
		} else if tls_mode != 'none' {
			imap_cmd(mut c, 'STARTTLS', imap_args([]), cx.mk_element(cx.Element{})) or {
				return mk_err(imap_code('tls-required'), 'E_IMAP_TLS_REQUIRED: STARTTLS was advertised and then refused (${err.msg()}). A failed upgrade never falls back to cleartext under :required OR :opportunistic (imap.md §6.2)')
			}
			// §6.2 — any buffered plaintext across the upgrade is the
			// pre-handshake command-injection class; the session is refused
			// if it was non-empty.
			if c.rbuf.len > 0 {
				c.rbuf = []u8{}
				return mk_err(imap_code('tls-required'), 'E_IMAP_TLS_REQUIRED: the server sent octets after the STARTTLS acknowledgement and before the handshake; they are discarded and the session refused (the CVE-2011-0411 class, imap.md §6.2)')
			}
			imap_wrap_tls(mut c, imap_opt_of_map(opts, 'tls-verify') != 'false', imap_opt_of_map(opts,
				'tls-ca')) or { return imap_err_of(err) }
			// The pre-upgrade capability list was attacker-controlled and is
			// DISCARDED entirely (§5.1).
			c.caps = cx.mk_element(cx.Element{})
			if e := imap_refresh_caps(mut c) {
				return e
			}
		}
	}
	// step 5 — AUTHENTICATE. §1.2: credentials never cross an unprotected
	// connection under ANY `tls=` setting, which for IMAP means the opt-out
	// is only usable for an anonymous or pre-authenticated session (§6.2
	// point 3). The wall is the CLIENT's here because `sasl` cannot see a
	// connection (sasl.md §5).
	if !c.tls {
		return mk_err(imap_code('tls-required'), 'E_IMAP_TLS_REQUIRED: this session is not protected, and a credential never crosses an unprotected connection under any tls= setting — turning off the TLS requirement does not turn on cleartext credentials (imap.md §1.2, §6.2 point 3)')
	}
	if e := imap_authenticate(mut c, auth, opts) {
		return e
	}
	// step 6 — ENABLE. rev2 behavior is OPT-IN on the wire (RFC 9051
	// §6.3.1), and a client that skips it gets rev1 semantics from a rev2
	// server and does not notice.
	if imap_caps_is_rev2(c.caps) {
		imap_cmd(mut c, 'ENABLE', imap_args([]), cx.mk_element(cx.Element{})) or {}
	}
	mut items := [c.caps]
	if c.tls {
		items << imap_mk('tls', [['version', c.version]], [])
	}
	return imap_mk('imap-session', [['handle', '${c.id}'], ['url', '${u.scheme}://${u.host}:${u.port}']],
		items)
}

fn imap_refresh_caps(mut c ImapConn) ?cx.Node {
	res := imap_cmd(mut c, 'CAPABILITY', imap_args([]), cx.mk_element(cx.Element{})) or {
		return imap_err_of(err)
	}
	for r in res.untagged {
		if caps := imap_child(r, 'imap-caps') {
			c.caps = caps
		}
	}
	if res.tagged.is_element() {
		if caps := imap_child(res.tagged, 'imap-caps') {
			c.caps = caps
		}
	}
	return none
}

// imap_authenticate is §3.2: the credential and the framing are `sasl`'s,
// the `AUTHENTICATE` line and its mechanism policy are this module's.
fn imap_authenticate(mut c ImapConn, auth cx.Node, opts cx.Node) ?cx.Node {
	mut advertised := []cx.Node{}
	for m in imap_children(c.caps, 'mech') {
		advertised << cx.mk_string(imap_text_of(m))
	}
	chosen := imap_pure_call('sasl-mechanisms', [
		cx.mk_element(cx.Element{
			name:  '__cx_seq__'
			items: advertised
		}),
		auth,
	]) or {
		return mk_err(imap_code('auth-unavailable'), 'E_IMAP_AUTH_UNAVAILABLE: the SASL registry is not in this profile')
	}
	if is_err_value(chosen) {
		// §3.1 step 5 / §3.2 — the IMAP `LOGIN` COMMAND (not the `LOGIN`
		// SASL mechanism) is the last resort: used only when the server
		// offers no `AUTHENTICATE` mechanism we accept, and NEVER in
		// cleartext under any `tls=` setting. That refusal is this
		// module's, because `sasl` cannot see a connection (sasl.md §5).
		// It is not the fall-back §3.2 forbids: falling back from
		// OAUTHBEARER to PLAIN sends a password where a token was meant,
		// and that is a CLASS change; this is the same password credential
		// carried by the only command left.
		secret := imap_attr_of(auth, 'secret')
		if c.tls && secret != '' && !imap_caps_supports(c.caps, 'LOGINDISABLED') {
			login_args := imap_args([
				imap_mk('string', [], [imap_mk_string(imap_attr_of(auth, 'authcid'))]),
				imap_mk('string', [], [imap_mk_string(secret)]),
			])
			imap_cmd(mut c, 'LOGIN', login_args, cx.mk_element(cx.Element{})) or {
				return mk_err(imap_code('auth-failed'), 'E_IMAP_AUTH_FAILED: ${err.msg().all_after('|')}')
			}
			c.caps = cx.mk_element(cx.Element{})
			if e := imap_refresh_caps(mut c) {
				return e
			}
			return none
		}
		// §3.2 — sasl's own CXER5901 rides this module's 5809 as [cause],
		// never a silent fall-back.
		return imap_mk('err', [['code', imap_code('auth-unavailable')],
			['message', 'E_IMAP_AUTH_UNAVAILABLE: no acceptable SASL mechanism for this credential against the advertised set (imap.md §3.2)']],
			[imap_mk('cause', [['code', imap_attr_of(chosen, 'code')],
				['message', imap_attr_of(chosen, 'message')]], [])])
	}
	mech := imap_text_of(chosen)
	if mech == '' {
		return mk_err(imap_code('auth-unavailable'), 'E_IMAP_AUTH_UNAVAILABLE: the registry named no mechanism')
	}
	ir := imap_pure_call('sasl-initial-response', [auth]) or {
		return mk_err(imap_code('auth-unavailable'), 'E_IMAP_AUTH_UNAVAILABLE: the SASL registry is not in this profile')
	}
	if is_err_value(ir) {
		return ir
	}
	// `sasl:initial-response` returns the RFC 4959 initial response ALREADY
	// base64-framed — the same octets `smtp` puts after its `AUTH <MECH>`,
	// which is what sasl.md §7.3 pins. Encoding it again would send the
	// base64 of the base64, and the server would decode one layer and see
	// a credential nobody has.
	// The initial response is a BYTES-typed scalar, and `xpath_string_value`
	// renders a bytes scalar rather than handing back the octets it carries —
	// so it is read through the same bytes reader `smtp` uses on the same
	// value, which is the only thing that gets the base64 text out verbatim.
	args := imap_args([imap_mk('mechanism', [], [imap_mk_string(mech)]),
		imap_mk('initial-response', [], [imap_mk_string(imap_bytes_of(ir).bytestr())])])
	imap_cmd(mut c, 'AUTHENTICATE', args, cx.mk_element(cx.Element{})) or {
		return mk_err(imap_code('auth-failed'), 'E_IMAP_AUTH_FAILED: ${err.msg().all_after('|')}')
	}
	// The post-authentication capability list replaces the pre-auth one
	// (§5.1); a server that did not re-send it is asked.
	c.caps = cx.mk_element(cx.Element{})
	if e := imap_refresh_caps(mut c) {
		return e
	}
	return none
}

// ── session lookup ──────────────────────────────────────────────────────

fn imap_session_of(n cx.Node) ?&ImapConn {
	if !n.is_element() || n.element().name != 'imap-session' {
		return none
	}
	id := imap_attr_of(n, 'handle').int()
	mut mu := imap_mu()
	mu.lock()
	s := g_imap_sessions[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return s
}

fn imap_need_session(args []cx.Node, verb string) !&ImapConn {
	if args.len < 1 {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: ${verb} expects the [imap-session …] value connect returned (imap.md §3.3)')
	}
	c := imap_session_of(args[0]) or {
		return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: ${verb} expects the [imap-session …] value connect returned; this value names no live session (imap.md §3.3)')
	}
	return c
}

// ── §3.3 mailbox verbs ──────────────────────────────────────────────────

fn imap_logout_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/logout') {
		return d
	}
	mut c := imap_need_session(args, 'logout') or { return imap_err_of(err) }
	imap_cmd(mut c, 'LOGOUT', imap_args([]), cx.mk_element(cx.Element{})) or {}
	c.close()
	mut mu := imap_mu()
	mu.lock()
	g_imap_sessions.delete(c.id)
	mu.unlock()
	return imap_mk_null()
}

fn imap_list_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/list') {
		return d
	}
	mut c := imap_need_session(args, 'list') or { return imap_err_of(err) }
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: list expects a pattern')
	}
	pattern := imap_arg_str(args[1]) or { '*' }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	mut items := [imap_mk('mailbox', [], [imap_mk_string('')]),
		imap_mk('mailbox', [], [imap_mk_string(pattern)])]
	status_items := imap_opt_seq(opts, 'status')
	if status_items.len > 0 {
		mut si := []cx.Node{}
		for s in status_items {
			si << s
		}
		items << cx.mk_element(cx.Element{
			name:  'items'
			items: si
		})
	}
	res := imap_cmd(mut c, 'LIST', imap_args(items), opts) or { return imap_err_of(err) }
	mut out := []cx.Node{}
	for r in res.untagged {
		if mb := imap_child(r, 'mailbox') {
			out << mb
		}
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: out
	})
}

fn imap_select_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/select') {
		return d
	}
	mut c := imap_need_session(args, 'select') or { return imap_err_of(err) }
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: select expects a mailbox name')
	}
	mailbox := imap_arg_str(args[1]) or { '' }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	mut sel_args := [imap_mk('mailbox', [], [imap_mk_string(mailbox)])]
	if st := imap_child_of_opts(opts, 'qresync') {
		sel_args << st
	}
	verb := if imap_opt_flag(opts, 'read-only', false) { 'EXAMINE' } else { 'SELECT' }
	res := imap_cmd(mut c, verb, imap_args(sel_args), opts) or { return imap_err_of(err) }
	c.mailbox = mailbox
	return imap_mailbox_of_select(mailbox, res)
}

// imap_mailbox_of_select folds the untagged SELECT group into ONE
// `[mailbox …]`. §5.5: the value has no `recent` attribute in any dialect,
// so no caller can come to depend on one.
fn imap_mailbox_of_select(mailbox string, res ImapExchangeResult) cx.Node {
	mut attrs := [['name', mailbox]]
	mut items := []cx.Node{}
	for r in res.untagged {
		name := imap_attr_of(r, 'name')
		resp_code := imap_attr_of(r, 'code')
		if name == 'EXISTS' {
			attrs << ['exists', imap_attr_of(r, 'number')]
		}
		if name == 'FLAGS' {
			for f in imap_children(r, 'flag') {
				items << imap_mk('flag', [], [imap_mk_string(imap_text_of(f))])
			}
		}
		if resp_code == 'permanentflags' {
			for f in imap_children(r, 'permanent-flag') {
				items << imap_mk('permanent-flag', [], [imap_mk_string(imap_text_of(f))])
			}
		}
		for pair in [['uidvalidity', 'uidvalidity'], ['uidnext', 'uidnext'],
			['highestmodseq', 'highest-modseq']] {
			if resp_code == pair[0] {
				if a := imap_child(r, 'arg') {
					attrs << [pair[1], imap_text_of(a)]
				}
			}
		}
	}
	if res.tagged.is_element() {
		attrs << ['read-only', if imap_attr_of(res.tagged, 'code') == 'read-only' {
			'true'
		} else {
			'false'
		}]
	}
	return imap_mk('mailbox', attrs, items)
}

fn imap_unselect_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/unselect') {
		return d
	}
	mut c := imap_need_session(args, 'unselect') or { return imap_err_of(err) }
	imap_cmd(mut c, 'UNSELECT', imap_args([]), cx.mk_element(cx.Element{})) or {
		return imap_err_of(err)
	}
	c.mailbox = ''
	return imap_mk_null()
}

fn imap_status_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/status') {
		return d
	}
	mut c := imap_need_session(args, 'status') or { return imap_err_of(err) }
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: status expects a mailbox name')
	}
	mailbox := imap_arg_str(args[1]) or { '' }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	mut si := imap_opt_seq(opts, 'items')
	if si.len == 0 {
		si = [imap_mk_string('messages'), imap_mk_string('uidnext'), imap_mk_string('uidvalidity'),
			imap_mk_string('unseen'), imap_mk_string('highest-modseq')]
	}
	items := [imap_mk('mailbox', [], [imap_mk_string(mailbox)]),
		cx.mk_element(cx.Element{
			name:  'items'
			items: si
		})]
	res := imap_cmd(mut c, 'STATUS', imap_args(items), opts) or { return imap_err_of(err) }
	for r in res.untagged {
		if mb := imap_child(r, 'mailbox') {
			return mb
		}
	}
	return imap_mk('mailbox', [['name', mailbox]], [])
}

fn imap_simple_mailbox_impl(args []cx.Node, verb string) cx.Node {
	if d := cap_guard('net', 'imap/${verb.to_lower()}') {
		return d
	}
	mut c := imap_need_session(args, verb.to_lower()) or { return imap_err_of(err) }
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: ${verb.to_lower()} expects a mailbox name')
	}
	mailbox := imap_arg_str(args[1]) or { '' }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	imap_cmd(mut c, verb, imap_args([imap_mk('mailbox', [], [imap_mk_string(mailbox)])]),
		opts) or { return imap_err_of(err) }
	if verb == 'CREATE' {
		return imap_mk('mailbox', [['name', mailbox]], [])
	}
	return imap_mk_null()
}

fn imap_rename_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/rename') {
		return d
	}
	mut c := imap_need_session(args, 'rename') or { return imap_err_of(err) }
	if args.len < 3 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: rename expects a from and a to name')
	}
	from := imap_arg_str(args[1]) or { '' }
	to := imap_arg_str(args[2]) or { '' }
	imap_cmd(mut c, 'RENAME', imap_args([imap_mk('mailbox', [], [imap_mk_string(from)]),
		imap_mk('mailbox', [], [imap_mk_string(to)])]), cx.mk_element(cx.Element{})) or {
		return imap_err_of(err)
	}
	return imap_mk_null()
}

fn imap_subscribe_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/subscribe') {
		return d
	}
	mut c := imap_need_session(args, 'subscribe') or { return imap_err_of(err) }
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: subscribe expects a mailbox name')
	}
	mailbox := imap_arg_str(args[1]) or { '' }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	verb := if imap_opt_flag(opts, 'subscribe', true) { 'SUBSCRIBE' } else { 'UNSUBSCRIBE' }
	imap_cmd(mut c, verb, imap_args([imap_mk('mailbox', [], [imap_mk_string(mailbox)])]),
		opts) or { return imap_err_of(err) }
	return imap_mk_null()
}

// ── §3.4 message verbs ──────────────────────────────────────────────────

// imap_uid_opts re-packs a caller's `$opts::map` as the `[opts …]` ELEMENT
// the renderer reads, with the UID-addressing flag §5.6 makes mandatory on
// the client side.
//
// The options land as ATTRIBUTES and not as children, because that is what
// `imap_opt_str` reads off an element — an options value assembled as
// `[opts [uid value=true]]` answers '' for `uid`, and every UID command
// would then go out SEQUENCE-NUMBERED without a diagnostic: exactly the
// renumbering race §2.3 exists to close, re-entering through the option
// reader. A caller option whose value is not a scalar (a `[policy]`, a
// `[sync-state]`) rides as a child, where the element-valued reader finds
// it.
fn imap_uid_opts(opts cx.Node, extra [][]string) cx.Node {
	mut attrs := [['uid', 'true']]
	for e in extra {
		if e.len == 2 && e[1] != '' {
			attrs << e
		}
	}
	mut items := []cx.Node{}
	for e in opts.map_entries() {
		if e.is_decl() {
			continue
		}
		if e.value.is_scalar_node() {
			attrs << [e.key_str(), cx.scalar_value_str_public(e.value.scalar_value())]
		} else {
			items << e.value
		}
	}
	if opts.is_element() {
		for a in opts.element().attrs {
			attrs << [a.name, cx.scalar_value_str_public(a.value)]
		}
		for it in opts.element().items {
			items << it
		}
	}
	return imap_mk('opts', attrs, items)
}

fn imap_fetch_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/fetch') {
		return d
	}
	mut c := imap_need_session(args, 'fetch') or { return imap_err_of(err) }
	if args.len < 3 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: fetch expects (session, uids, items)')
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{}) }
	tag := c.next_tag()
	octets := imap_render_client_command(tag, 'FETCH', imap_args([args[1], args[2]]),
		imap_uid_opts(opts, [][]string{}), c.caps) or { return imap_err_of(err) }
	c.write_all(octets) or {
		return mk_err(imap_code('connection-lost'), 'E_IMAP_CONNECTION_LOST: writing FETCH: ${err.msg()}')
	}
	// §3.4 — an ITERATOR, because a FETCH 1:* over a large mailbox is
	// unbounded server data and materializing it is how a client is
	// OOM-killed by its own mailbox.
	return imap_new_pull('fetch', c.id, 0, tag)
}

fn imap_search_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/search') {
		return d
	}
	mut c := imap_need_session(args, 'search') or { return imap_err_of(err) }
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: search expects a [search …] AST; a string query is not accepted anywhere in this module (imap.md §3.5)')
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	res := imap_cmd(mut c, 'SEARCH', imap_args([args[1]]), imap_uid_opts(opts, [][]string{})) or {
		return imap_err_of(err)
	}
	for r in res.untagged {
		if sr := imap_child(r, 'search-result') {
			return sr
		}
	}
	return imap_mk('search-result', [], [])
}

fn imap_store_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/store') {
		return d
	}
	mut c := imap_need_session(args, 'store') or { return imap_err_of(err) }
	if args.len < 3 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: store expects (session, uids, op)')
	}
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{}) }
	res := imap_cmd(mut c, 'STORE', imap_args([args[1], args[2]]), imap_uid_opts(opts,
		[][]string{})) or { return imap_err_of(err) }
	mut out := []cx.Node{}
	for r in res.untagged {
		if m := imap_child(r, 'msg') {
			out << m
		}
	}
	// CONDSTORE's conditional store: the failed UIDs come back rather than
	// being silently overwritten (§3.4).
	if res.tagged.is_element() {
		if imap_attr_of(res.tagged, 'code') == 'modified' {
			for a in imap_children(res.tagged, 'arg') {
				out << imap_mk('failed', [['uids', imap_text_of(a)]], [])
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: out
	})
}

fn imap_copy_move_impl(args []cx.Node, verb string) cx.Node {
	if d := cap_guard('net', 'imap/${verb.to_lower()}') {
		return d
	}
	mut c := imap_need_session(args, verb.to_lower()) or { return imap_err_of(err) }
	if args.len < 3 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: ${verb.to_lower()} expects (session, uids, mailbox)')
	}
	mailbox := imap_arg_str(args[2]) or { '' }
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{}) }
	res := imap_cmd(mut c, verb, imap_args([args[1], imap_mk('mailbox', [], [imap_mk_string(mailbox)])]),
		imap_uid_opts(opts, [][]string{})) or { return imap_err_of(err) }
	if res.tagged.is_element() {
		if cu := imap_child(res.tagged, 'copyuid') {
			return cu
		}
	}
	return imap_mk('copyuid', [], [])
}

fn imap_expunge_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/expunge') {
		return d
	}
	mut c := imap_need_session(args, 'expunge') or { return imap_err_of(err) }
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
	mut items := []cx.Node{}
	mut uid := false
	if s := imap_child_of_opts(opts, 'uids') {
		items << s
		uid = true
	}
	eopts := if uid { imap_uid_opts(opts, [][]string{}) } else { opts }
	res := imap_cmd(mut c, 'EXPUNGE', imap_args(items), eopts) or { return imap_err_of(err) }
	mut out := []cx.Node{}
	for r in res.untagged {
		for v in imap_children(r, 'vanished') {
			// §3.4's `[returns [sequence int]]` — the UIDs come back as
			// NUMBERS, because a caller that has to re-parse them to compare
			// them is a caller that will compare them as strings once.
			out << cx.mk_int(imap_attr_of(v, 'uid').i64())
		}
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: out
	})
}

fn imap_append_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/append') {
		return d
	}
	mut c := imap_need_session(args, 'append') or { return imap_err_of(err) }
	if args.len < 3 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: append expects (session, mailbox, message)')
	}
	mailbox := imap_arg_str(args[1]) or { '' }
	opts := if args.len > 3 { args[3] } else { cx.mk_element(cx.Element{}) }
	octets := imap_message_octets(args[2]) or { return imap_err_of(err) }
	mut items := [imap_mk('mailbox', [], [imap_mk_string(mailbox)])]
	for f in imap_opt_seq(opts, 'flags') {
		items << imap_mk('flag', [], [imap_mk_string(imap_text_of(f))])
	}
	d := imap_opt_of_map(opts, 'internal-date')
	if d != '' {
		items << imap_mk('internal-date', [], [imap_mk_string(d)])
	}
	items << imap_mk('body', [], [imap_mk_string(octets.bytestr())])
	res := imap_cmd(mut c, 'APPEND', imap_args(items), opts) or { return imap_err_of(err) }
	if res.tagged.is_element() {
		if au := imap_child(res.tagged, 'appenduid') {
			return au
		}
	}
	return imap_mk('appenduid', [], [])
}

// imap_message_octets is §3.4's two-shape argument: an `[message]` is
// emitted with `email:emit`; `bytes` are transmitted VERBATIM. The bytes
// path exists precisely because re-emitting a signed message breaks its
// signature.
fn imap_message_octets(msg cx.Node) ![]u8 {
	if msg.is_scalar_node() {
		v := msg.scalar_value()
		if v.is_string() {
			return code.scalar_octets(msg, v)
		}
	}
	if msg.is_element() && msg.element().name == 'message' {
		emitted := code.email_stdlib_builtin('email-emit', [msg]) or {
			return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: cx-stdlib/email is not in this profile, so an [message] cannot be emitted; pass the octets instead')
		}
		if is_err_value(emitted) {
			return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: email:emit refused the [message]: ${imap_attr_of(emitted,
				'message')}')
		}
		return imap_bytes_of(emitted)
	}
	return error('${imap_code('arg-invalid')}|E_IMAP_ARG_INVALID: append takes an [message …] element or the message octets as bytes (imap.md §3.4)')
}

// imap_sync_impl is §3.4's agent verb. A first run (no `$state`) performs
// ONLY a SELECT and returns a BASELINE with zero `[changed]` and zero
// `[vanished]` children: a return value whose SIZE depended on a mailbox's
// size would do it on exactly the call an agent makes first and least
// defensively.
fn imap_sync_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/sync') {
		return d
	}
	mut c := imap_need_session(args, 'sync') or { return imap_err_of(err) }
	state := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	have_state := state.is_element() && state.element().name == 'sync-state'
	mailbox := if have_state {
		imap_attr_of(state, 'mailbox')
	} else {
		m := imap_opt_of_map(opts, 'mailbox')
		if m == '' { 'INBOX' } else { m }
	}
	mut sel_args := [imap_mk('mailbox', [], [imap_mk_string(mailbox)])]
	if have_state {
		sel_args << state
	}
	sel := imap_cmd(mut c, 'SELECT', imap_args(sel_args), cx.mk_element(cx.Element{})) or {
		return imap_err_of(err)
	}
	mb := imap_mailbox_of_select(mailbox, sel)
	uidvalidity := imap_attr_of(mb, 'uidvalidity')
	// §2.4 — a UIDVALIDITY change invalidates the state, and `sync` SAYS SO
	// rather than returning changes computed against a mailbox that no
	// longer exists. That refusal IS the safety property.
	if have_state {
		want := imap_attr_of(state, 'uidvalidity')
		if want != '' && uidvalidity != '' && want != uidvalidity {
			return mk_err(imap_code('uidvalidity'), 'E_IMAP_UIDVALIDITY_CHANGED: the mailbox reports UIDVALIDITY ${uidvalidity} and the [sync-state] carries ${want}; every cached UID is meaningless, so NO changes are returned — discard the state and take a fresh baseline (imap.md §2.4)')
		}
	}
	next_state := imap_mk('sync-state', [['mailbox', mailbox], ['uidvalidity', uidvalidity],
		['uidnext', imap_attr_of(mb, 'uidnext')], ['modseq', imap_attr_of(mb, 'highest-modseq')]],
		[])
	if !have_state {
		// The baseline: the state to persist, and the statement that nothing
		// is known to have changed SINCE it. No FETCH is emitted at all.
		return imap_mk('changes', [['baseline', 'true']], [next_state])
	}
	c.mailbox = mailbox
	modseq := imap_attr_of(state, 'modseq')
	qresync := imap_caps_supports(c.caps, 'QRESYNC')
	set := imap_set_from_spec('1:*') or { return imap_err_of(err) }
	items := cx.mk_element(cx.Element{
		name:  'items'
		items: [imap_mk_string('uid'), imap_mk_string('flags'), imap_mk_string('modseq')]
	})
	res := imap_cmd(mut c, 'FETCH', imap_args([set, items]), imap_uid_opts(opts, [
		['changed-since', modseq],
		['vanished', if qresync { 'true' } else { '' }],
	])) or { return imap_err_of(err) }
	mut kids := []cx.Node{}
	mut n := 0
	for r in res.untagged {
		for v in imap_children(r, 'vanished') {
			kids << imap_mk('vanished', [['uid', imap_attr_of(v, 'uid')]], [])
			n++
		}
		if m := imap_child(r, 'msg') {
			mut flags := []cx.Node{}
			for f in imap_children(m, 'flag') {
				flags << imap_mk('flag', [], [imap_mk_string(imap_text_of(f))])
			}
			kids << imap_mk('changed', [['uid', imap_attr_of(m, 'uid')],
				['modseq', imap_attr_of(m, 'modseq')]], flags)
			n++
		}
		if n > 100000 {
			return mk_err(imap_code('size'), 'E_IMAP_SIZE_EXCEEDED: this sync accumulated more than max-sync-changes changes; discard the state and take a fresh baseline (imap.md §3.4)')
		}
	}
	kids << next_state
	mut attrs := [][]string{}
	if !qresync {
		// Against a server without QRESYNC the vanished set was COMPUTED
		// rather than reported, and the caller is told so.
		attrs << ['degraded', 'true']
	}
	return imap_mk('changes', attrs, kids)
}

fn imap_idle_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/idle') {
		return d
	}
	mut c := imap_need_session(args, 'idle') or { return imap_err_of(err) }
	// §3.4 — `idle` "re-issues DONE/IDLE before the 29-minute limit RFC
	// 2177 §3 advises". `opts.reissue` is the period, defaulting to the 25
	// minutes that limit leaves room under; it exists so the re-issue can
	// be MEASURED on a wire in a test rather than asserted from the source
	// (#1426 item 3), and so a deployment behind a middlebox with a
	// shorter idle cut can shorten it.
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
	tag := c.next_tag()
	octets := imap_render_client_command(tag, 'IDLE', imap_args([]), cx.mk_element(cx.Element{}),
		c.caps) or { return imap_err_of(err) }
	c.write_all(octets) or {
		return mk_err(imap_code('connection-lost'), 'E_IMAP_CONNECTION_LOST: writing IDLE: ${err.msg()}')
	}
	return imap_new_pull_every('idle', c.id, 0, tag, imap_duration_opt(opts, 'reissue',
		imap_idle_refresh))
}

fn imap_noop_impl(args []cx.Node) cx.Node {
	if d := cap_guard('net', 'imap/noop') {
		return d
	}
	mut c := imap_need_session(args, 'noop') or { return imap_err_of(err) }
	res := imap_cmd(mut c, 'NOOP', imap_args([]), cx.mk_element(cx.Element{})) or {
		return imap_err_of(err)
	}
	return cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: res.untagged
	})
}

// ── the pull iterator (§3.4's fetch and idle, §3.7's accept) ────────────

struct ImapPull {
mut:
	id        int
	kind      string
	conn_id   int
	server_id int
	tag       string
	started   time.Time
	reissue   time.Duration
	done      bool
}

fn imap_new_pull(kind string, conn_id int, server_id int, tag string) cx.Node {
	return imap_new_pull_every(kind, conn_id, server_id, tag, imap_idle_refresh)
}

fn imap_new_pull_every(kind string, conn_id int, server_id int, tag string, reissue time.Duration) cx.Node {
	id := imap_next_id()
	mut p := &ImapPull{
		id:        id
		kind:      kind
		conn_id:   conn_id
		server_id: server_id
		tag:       tag
		started:   time.now()
		reissue:   reissue
	}
	mut mu := imap_mu()
	mu.lock()
	g_imap_pulls[id] = p
	mu.unlock()
	return cx.new_iterator(.iter_imap_pull, [imap_mk('imap-pull', [['handle', '${id}'],
		['kind', kind]], [])])
}

// imap_next_pull yields the next batch for a pull handle, or `none` when
// the source is exhausted. Everything it knows about IMAP it learned from
// the value the codec returned.
pub fn imap_next_pull(handle cx.Node) ?[]cx.Node {
	id := imap_attr_of(handle, 'handle').int()
	mut mu := imap_mu()
	mu.lock()
	mut p := g_imap_pulls[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	if p.done {
		return none
	}
	match p.kind {
		'fetch', 'idle' {
			mut c := g_imap_sessions[p.conn_id] or {
				p.done = true
				return none
			}
			for {
				// §3.4 — `idle` "re-issues DONE/IDLE before the 29-minute
				// limit RFC 2177 §3 advises", so WE end the IDLE rather than
				// the peer ending the session. The check sits before the
				// read because a read blocks, and a re-issue after the peer
				// has already timed out is a reconnect, not a refresh.
				if p.kind == 'idle' && p.reissue > 0 && time.since(p.started) >= p.reissue {
					// The DONE handshake is a round trip, not a wait for
					// the mailbox: it gets the ordinary budget back.
					c.set_read_window(imap_io_timeout)
					c.write_all('DONE\r\n'.bytes()) or {
						p.done = true
						return none
					}
					for {
						done_r := c.read_response() or {
							p.done = true
							return none
						}
						if imap_attr_of(done_r, 'tag') == p.tag {
							break
						}
					}
					next_tag := c.next_tag()
					again := imap_render_client_command(next_tag, 'IDLE', imap_args([]),
						cx.mk_element(cx.Element{}), c.caps) or {
						p.done = true
						return none
					}
					c.write_all(again) or {
						p.done = true
						return none
					}
					p.tag = next_tag
					p.started = time.now()
				}
				if p.kind == 'idle' && p.reissue > 0 {
					c.set_read_window(p.started.add(p.reissue) - time.now())
				}
				r := c.read_response() or {
					if p.kind == 'idle' && p.reissue > 0 && imap_read_lapsed(err) {
						continue
					}
					c.set_read_window(imap_io_timeout)
					p.done = true
					return none
				}
				tag := imap_attr_of(r, 'tag')
				if tag == p.tag {
					c.set_read_window(imap_io_timeout)
					p.done = true
					return none
				}
				if tag == '+' {
					continue
				}
				c.set_read_window(imap_io_timeout)
				if p.kind == 'fetch' {
					if m := imap_child(r, 'msg') {
						// §6.2 point 4 — "the session value and every [msg]
						// provenance carry a [tls] child (or its absence)",
						// so a journal fold can answer "did this message
						// cross protected" per operation rather than by
						// archaeology over a deployment's history.
						if c.tls {
							return [imap_node_with_child(m, imap_mk('tls', [['version', c.version]],
								[]))]
						}
						return [m]
					}
					continue
				}
				return [r]
			}
		}
		'accept' {
			if xs := imap_next_exchanges(p.server_id) {
				return xs
			}
			return none
		}
		else {
			p.done = true
			return none
		}
	}
	return none
}

// ── §3.7 the serve loop ─────────────────────────────────────────────────

struct ImapServer {
mut:
	id           int
	listener_id  int
	url          string
	policy       cx.Node
	opts         cx.Node
	stopping     bool
	grace        time.Duration
	// §3.7's three served-side timeouts, resolved once at bind so every
	// connection this server accepts is governed by the same value.
	read_timeout     time.Duration
	idle_timeout     time.Duration
	pre_auth_timeout time.Duration
	// §5.4's rate window, read off the POLICY (where it is authored) and
	// held here because the window is a span of the driver's clock — the
	// pure machine counts, this side measures (§4).
	rate_window  time.Duration
	active_conn  int
	active_state cx.Node
	active_open  bool
	active_until time.Time
	live         map[int]string // connection id -> selected mailbox
}

struct ImapExchange {
mut:
	id        int
	conn_id   int
	op        cx.Node
	state     cx.Node
	answered  bool
	server_id int
}

// imap_validate_bind is R-SMTP-5 (a) plus the one thing a STARTTLS listener
// needs and cannot invent (RULED: 1421-a). A `tcp://` bind whose policy is not
// `tls=:none` WILL advertise `STARTTLS`, so it must carry the `cert`/`key` the
// upgrade presents. Without them it would advertise an upgrade it cannot
// perform, which is the failure §6.2 calls the harder one to read: a failed
// upgrade never falls back to cleartext, so by the time it is visible the
// client has already committed. The identity is therefore checked at BIND
// time, where a deployment can act on it, rather than per connection.
fn imap_validate_bind(url string, tls_mode string, opts cx.Node) ?cx.Node {
	if url.starts_with('imap://') || url.starts_with('imaps://') {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: "${url}" is a CLIENT URL. A bind names a socket: tls://0.0.0.0:993 for implicit TLS, tcp://0.0.0.0:143 for a cleartext listener (imap.md §3.7, §6.1)')
	}
	if !url.starts_with('tcp://') && !url.starts_with('tls://') {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: a bind URL is a net transport URL — tcp:// or tls:// (imap.md §3.7, net.md §3.3)')
	}
	if url.starts_with('tcp://') && tls_mode != 'none' {
		if net_opts_tls_str(opts, 'cert') == '' || net_opts_tls_str(opts, 'key') == '' {
			return mk_err(imap_code('tls-required'), 'E_IMAP_TLS_REQUIRED: a tcp:// bind under tls=:${tls_mode} advertises STARTTLS (RFC 9051 §6.2.1) and must therefore carry the identity the upgrade presents — opts.tls.cert + opts.tls.key, the same pair tls:// binds with. Refusing at bind rather than advertising an upgrade that cannot be performed: a failed upgrade never falls back to cleartext (imap.md §6.2), so by the time the failure is visible the client has already committed. Bind tls:// for implicit TLS (RFC 8314, port 993), or set tls=:none for an explicitly cleartext listener')
		}
	}
	return none
}

fn imap_serve_policy(opts cx.Node) cx.Node {
	if p := imap_child_of_opts(opts, 'policy') {
		return p
	}
	return cx.mk_element(cx.Element{ name: 'imap-policy' })
}

fn imap_listen_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: listen expects a bind URL')
	}
	url := imap_arg_str(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: listen expects the bind URL as a string')
	}
	if d := cap_guard('net', 'imap/listen ${url}') {
		return d
	}
	opts := if args.len > 1 { args[1] } else { cx.mk_element(cx.Element{}) }
	policy := imap_serve_policy(opts)
	tls_mode := imap_attr_of(policy, 'tls').trim_left(':').to_lower()
	if e := imap_validate_bind(url, if tls_mode == '' { 'required' } else { tls_mode }, opts) {
		return e
	}
	return imap_bind(url, policy, opts)
}

fn imap_bind(url string, policy cx.Node, opts cx.Node) cx.Node {
	addr := cxnet.parse_transport_url(url, true) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: ${url}: ${err.msg()}')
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
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: the listener carries no handle')
	}
	mut srv := &ImapServer{
		id:          imap_next_id()
		listener_id: lid
		url:         url
		policy:      policy
		opts:        opts
		// §3.7's `grace-period` (default 30s) is what `stop` drains for.
		grace: imap_duration_opt(opts, 'grace-period', 30 * time.second)
		// §3.7's three served-side timeouts, with §3.7's own defaults.
		// `read-timeout` is 30m because RFC 9051 §5.4 forbids timing an
		// AUTHENTICATED session out in under thirty minutes; `idle-timeout`
		// is 29m so WE end the IDLE rather than the peer ending the
		// session (RFC 2177 §3), and 29m is the ceiling, not a target;
		// `pre-auth-timeout` is 1m because an unauthenticated session gets
		// no thirty-minute grace.
		read_timeout:     imap_duration_opt(opts, 'read-timeout', 30 * time.minute)
		idle_timeout:     imap_duration_opt(opts, 'idle-timeout', 29 * time.minute)
		pre_auth_timeout: imap_duration_opt(opts, 'pre-auth-timeout', time.minute)
		rate_window:      imap_policy_window(policy)
	}
	if srv.idle_timeout > 29 * time.minute {
		// RFC 2177 §3's advisory is a CEILING: a server that lets an IDLE
		// stand longer than 29 minutes is the peer's problem to end, which
		// is the session drop §3.7 exists to avoid. Clamped rather than
		// refused, because a deployment that asked for an hour wants a long
		// IDLE, not a dead bind.
		srv.idle_timeout = 29 * time.minute
	}
	mut mu := imap_mu()
	mu.lock()
	g_imap_servers[srv.id] = srv
	mu.unlock()
	tls_mode := imap_attr_of(policy, 'tls').trim_left(':').to_lower()
	if tls_mode == 'none' || tls_mode == 'opportunistic' {
		imap_audit_downgrade(url, tls_mode)
	}
	return imap_mk('imap-server', [['handle', '${srv.id}'], ['url', url], ['listener', '${lid}']],
		[policy])
}

// imap_duration_opt reads a `30s` / `29m` / `1h` / `250ms` option. A bare
// number is read as seconds, which is the one spelling a caller who forgets
// the unit is likely to mean.
fn imap_duration_opt(opts cx.Node, key string, def time.Duration) time.Duration {
	return imap_duration_text(imap_opt_of_map(opts, key), def)
}

// imap_duration_text is the same reader over a bare string, so a duration
// authored on the POLICY (§5.4's `[rate window=…]`) and one authored in
// `opts` (§3.7's timeouts) are read by ONE function. Two readers is how a
// `250ms` window becomes 250 seconds on one side of a module.
fn imap_duration_text(text string, def time.Duration) time.Duration {
	s := text.trim_space()
	if s == '' {
		return def
	}
	if s.ends_with('ms') {
		return s#[..-2].i64() * time.millisecond
	}
	unit := s[s.len - 1]
	n := s#[..-1].i64()
	return match unit {
		`s` { n * time.second }
		`m` { n * time.minute }
		`h` { n * time.hour }
		else { s.i64() * time.second }
	}
}

// imap_policy_window reads §5.4's `[rate window=…]` span off the policy. A
// window with no `max` is not a bound and is left at zero: the pure machine
// refuses on the COUNT, and a count of zero refuses nothing.
fn imap_policy_window(policy cx.Node) time.Duration {
	for r in imap_children(policy, 'rate') {
		return imap_duration_text(imap_attr_of(r, 'window'), 0)
	}
	return 0
}

// ImapReadOutcome is what one bounded read off a served socket can be. The
// THIRD case is the one this file did not have before #1426: a peer that
// sends nothing is not a peer that closed, and reading the two as one is
// how a stalled connection held a slot until the process stopped.
enum ImapReadOutcome {
	data
	timeout
	closed
}

// imap_read_window performs ONE read off a served connection bounded by
// `window`, and says which of the three things happened.
//
// It goes to the handle rather than through `code`'s `net_h_read_step`,
// because that function can only report a lapse as `.timeout` for a TCP
// conn carrying a
// configured deadline: `net_arm_read_deadline` does not reach the TLS read
// path (mbedTLS owns its own), so on a PROTECTED connection — the only
// kind an authenticated IMAP session ever runs over (§6.2), whether it was
// born protected on a `tls://` bind or reached that state through
// `STARTTLS` (RULED: 1421-a), because both end in a TLS handle — a lapse
// would arrive as `.eof` and be indistinguishable from a client that hung
// up. A timeout that cannot be told from a close cannot be answered with a
// `* BYE`, and §3.7's whole point is that the peer is TOLD.
//
// The budget is enforced on the RAW SOCKET, and that is not belt and
// braces — it is the only thing that enforces it at all on a served TLS
// connection. An ACCEPTED `SSLConn` is set up against the LISTENER's
// config with a BLOCKING bio (`mbedtls_net_recv_timeout`), so the read
// waits for the timeout on the config the ssl context actually holds — the
// listener's 41s default — and `set_read_timeout`, which writes the
// PER-CONNECTION config the context never reads, cannot shorten it.
// Measured, not inferred: with a 700ms `pre-auth-timeout` the `* BYE`
// reached a peer 41 seconds after the greeting. `wait_for_read` is a pure
// select() on the handle that never touches the TLS context, so the budget
// is the budget; the `read` below is entered only once the socket has
// something for it, and mbedTLS's own timeout stays armed underneath as
// the second spelling of the same lapse.
fn imap_read_window(id int, window time.Duration) (ImapReadOutcome, []u8) {
	mut h := net_lookup(id) or { return ImapReadOutcome.closed, []u8{} }
	mut tmp := []u8{len: imap_read_chunk}
	if h.ssl != unsafe { nil } {
		mut c := h.ssl
		c.set_read_timeout(window)
		c.wait_for_read(window) or { return ImapReadOutcome.timeout, []u8{} }
		n := c.read(mut tmp) or {
			// TWO spellings, and both are this window running out rather
			// than a peer hanging up: mbedTLS's own read timeout says "did
			// not receive any data within", and the `select()` under
			// `wait_for_read` returns V's `net: op timed out`. Reading
			// either as a close is how a stalled connection would be shut
			// down with NO `* BYE` — the silent drop §5.4 refuses.
			if imap_read_lapsed(err) {
				return ImapReadOutcome.timeout, []u8{}
			}
			return ImapReadOutcome.closed, []u8{}
		}
		if n <= 0 {
			return ImapReadOutcome.closed, []u8{}
		}
		return ImapReadOutcome.data, tmp[..n].clone()
	}
	if h.conn != unsafe { nil } {
		mut c := h.conn
		c.set_read_timeout(window)
		n := c.read(mut tmp) or {
			if net_err_is_timeout(err) || imap_read_lapsed(err) {
				return ImapReadOutcome.timeout, []u8{}
			}
			return ImapReadOutcome.closed, []u8{}
		}
		if n <= 0 {
			return ImapReadOutcome.closed, []u8{}
		}
		return ImapReadOutcome.data, tmp[..n].clone()
	}
	return ImapReadOutcome.closed, []u8{}
}

// imap_conn_budget is §3.7's three timeouts read off the SESSION STATE:
// which one governs is a property of the phase the fold last reported, and
// the fold reports it on every step.
//
//   idling                    → `idle-timeout` (RFC 2177 §3, 29m ceiling)
//   greeting/not-authenticated → `pre-auth-timeout` (no 30-minute grace)
//   authenticated/selected     → `read-timeout` (RFC 9051 §5.4's 30m floor)
fn imap_conn_budget(srv &ImapServer, state cx.Node) (time.Duration, string) {
	if imap_attr_of(state, 'idling') == 'true' {
		return srv.idle_timeout, 'idle-timeout'
	}
	phase := imap_attr_of(state, 'phase')
	if phase == 'greeting' || phase == 'not-authenticated' || phase == '' {
		return srv.pre_auth_timeout, 'pre-auth-timeout'
	}
	return srv.read_timeout, 'read-timeout'
}

// imap_timeout_bye is the line a timed-out served connection is closed
// with. RFC 9051 §5.4 gives the wording — `* BYE Autologout; idle for too
// long` — and §3.7 names it for each of the three, because a client that
// is told why it was closed reconnects correctly and a client that sees a
// bare TCP reset reconnects immediately and forever.
fn imap_timeout_bye(which string, budget time.Duration) string {
	why := match which {
		'idle-timeout' { 'IDLE not renewed' }
		'pre-auth-timeout' { 'not authenticated' }
		else { 'no command completed' }
	}
	return '* BYE Autologout; ${why} within ${which} ${imap_duration_render(budget)}\r\n'
}

// imap_duration_render spells a budget the way §3.7's table spells it, so
// the BYE a peer reads names the opt an operator can change.
fn imap_duration_render(d time.Duration) string {
	// The arithmetic is i64, never Duration: `Duration / Duration` is a
	// Duration, and interpolating THAT renders `1ns`, not `1` — a BYE
	// naming a budget of `1ns` is worse than one naming none.
	ns := i64(d)
	if ns >= i64(time.hour) && ns % i64(time.hour) == 0 {
		return '${ns / i64(time.hour)}h'
	}
	if ns >= i64(time.minute) && ns % i64(time.minute) == 0 {
		return '${ns / i64(time.minute)}m'
	}
	if ns >= i64(time.second) && ns % i64(time.second) == 0 {
		return '${ns / i64(time.second)}s'
	}
	return '${ns / i64(time.millisecond)}ms'
}

// imap_audit_timeout is the journal line a timed-out connection leaves.
// It rides the same `audit:` witness channel §6.2's opt-out does (RULED:
// 1085-c-2), for the same reason: a connection dropped with no record is a
// connection an operator cannot tell from a network fault.
fn imap_audit_timeout(which string, budget time.Duration, peer string) {
	effects_trace_note('audit', 'imap/${which}: ${if peer == '' {
		'a served connection'
	} else {
		peer
	}} was closed with `* BYE` after ${imap_duration_render(budget)} (imap.md §3.7)')
}

fn imap_server_of(n cx.Node) ?&ImapServer {
	if !n.is_element() || n.element().name != 'imap-server' {
		return none
	}
	id := imap_attr_of(n, 'handle').int()
	mut mu := imap_mu()
	mu.lock()
	s := g_imap_servers[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return s
}

fn imap_accept_iter_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: accept-iter expects an [imap-server …]')
	}
	if d := cap_guard('net', 'imap/accept-iter') {
		return d
	}
	srv := imap_server_of(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: accept-iter expects the [imap-server …] value listen returned')
	}
	return imap_new_pull('accept', 0, srv.id, '')
}

fn imap_exchange_of(n cx.Node) ?&ImapExchange {
	if !n.is_element() || n.element().name != 'imap-exchange' {
		return none
	}
	id := imap_attr_of(n, 'handle').int()
	mut mu := imap_mu()
	mu.lock()
	e := g_imap_exchanges[id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
	return e
}

fn imap_exchange_op_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: exchange-op expects an [imap-exchange …]')
	}
	if d := cap_guard('net', 'imap/exchange-op') {
		return d
	}
	ex := imap_exchange_of(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: exchange-op expects an [imap-exchange …]')
	}
	return ex.op
}

// imap_respond writes the store's answer through the PURE renderer. A
// SECOND respond on one exchange is CXER5815 (§3.7): two answers to one
// command desynchronizes the tag discipline, and it is the CALLER's fault.
fn imap_respond_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: respond expects (exchange, result)')
	}
	if d := cap_guard('net', 'imap/respond') {
		return d
	}
	mut ex := imap_exchange_of(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: respond expects an [imap-exchange …]')
	}
	if ex.answered {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: this exchange has already been answered; one command takes exactly one result (imap.md §3.7)')
	}
	resumed := imap_state_with_result(ex.state, args[1])
	step := imap_pure_call('imap-server-step', [resumed, imap_mk_bytes([])]) or {
		return imap_mk_null()
	}
	if !is_err_value(step) {
		imap_write_step(ex.conn_id, step)
		mut mu := imap_mu()
		mu.lock()
		mut srv := g_imap_servers[ex.server_id] or {
			mu.unlock()
			ex.answered = true
			return imap_mk_null()
		}
		mu.unlock()
		if srv.active_open && srv.active_conn == ex.conn_id {
			if st := imap_child(step, 'state') {
				srv.active_state = st
				srv.live[ex.conn_id] = imap_attr_of(st, 'mailbox')
			}
		}
	}
	ex.answered = true
	return imap_mk_null()
}

fn imap_write_step(cid int, step cx.Node) {
	mut out := []u8{}
	for w in imap_children(step, 'write') {
		out << imap_text_of(w).bytes()
	}
	if out.len > 0 {
		imap_write_id(cid, out)
	}
}

// imap_notify is §3.7's push seam, and it is named in the spec so #1414
// has something to call. Every session with that mailbox selected receives
// the untagged data; this module never polls the store, does not subscribe
// to it, and does not know it is a store at all.
fn imap_notify_impl(args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: notify expects (server, event)')
	}
	if d := cap_guard('net', 'imap/notify') {
		return d
	}
	srv := imap_server_of(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: notify expects the [imap-server …] value listen returned')
	}
	for cid, mailbox in srv.live {
		lines := imap_notify_lines(args[1], mailbox)
		if lines.len == 0 {
			continue
		}
		mut out := []u8{}
		for l in lines {
			out << l.bytes()
		}
		imap_write_id(cid, out)
	}
	return imap_mk_null()
}

fn imap_stop_impl(args []cx.Node) cx.Node {
	if args.len < 1 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: stop expects an [imap-server …]')
	}
	if d := cap_guard('net', 'imap/stop') {
		return d
	}
	mut srv := imap_server_of(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: stop expects an [imap-server …]')
	}
	srv.stopping = true
	deadline := time.now().add(srv.grace)
	for time.now() < deadline {
		mut mu := imap_mu()
		mu.lock()
		live := g_imap_exchanges.len
		mu.unlock()
		if live == 0 {
			break
		}
		time.sleep(20 * time.millisecond)
	}
	// §3.7 — selected sessions are sent `* BYE Server shutting down` and
	// closed, which is the orderly IMAP shutdown and lets a client
	// reconnect rather than treating the drop as an error.
	for cid, _ in srv.live {
		imap_write_id(cid, '* BYE Server shutting down\r\n'.bytes())
		net_close_id(cid)
	}
	net_close_id(srv.listener_id)
	mut mu2 := imap_mu()
	mu2.lock()
	g_imap_servers.delete(srv.id)
	mu2.unlock()
	return imap_mk_null()
}

// ── the high-level serve (§3.7) ─────────────────────────────────────────

fn imap_serve_impl(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len < 2 {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: serve expects (url, handler) with optional opts')
	}
	url := imap_arg_str(args[0]) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: serve expects the bind URL as a string')
	}
	if d := cap_guard('net', 'imap/serve ${url}') {
		return d
	}
	opts := if args.len > 2 { args[2] } else { cx.mk_element(cx.Element{}) }
	policy := imap_serve_policy(opts)
	tls_mode := imap_attr_of(policy, 'tls').trim_left(':').to_lower()
	if e := imap_validate_bind(url, if tls_mode == '' { 'required' } else { tls_mode }, opts) {
		return e
	}
	server := imap_bind(url, policy, opts)
	if is_err_value(server) {
		return server
	}
	mut srv := imap_server_of(server) or {
		return mk_err(imap_code('arg-invalid'), 'E_IMAP_ARG_INVALID: the bound server carries no handle')
	}
	handler := args[1]
	if imap_opt_of_map(opts, 'block') == 'true' {
		imap_accept_loop(mut srv, handler, mut env)
		return server
	}
	// The accept thread gets an env built here and private to it (code's
	// spawn_env, cx-private#1657) — never `env`, a pointer to the caller's
	// stack MatchEnv that V would dereference only when the thread starts.
	tenv := env.spawn_env()
	spawn imap_accept_loop_spawned(srv, handler, tenv)
	return server
}

fn imap_accept_loop_spawned(srv &ImapServer, handler cx.Node, env MatchEnv) {
	mut s := unsafe { srv }
	mut e := env
	imap_accept_loop(mut s, handler, mut e)
}

const imap_max_consecutive_accept_failures = 256

fn imap_accept_loop(mut srv ImapServer, handler cx.Node, mut env MatchEnv) {
	mut consecutive_failures := 0
	for !srv.stopping {
		mut h := net_lookup(srv.listener_id) or { return }
		conn := cxnet.net_accept_real(mut h)
		if is_err_value(conn) {
			consecutive_failures++
			if consecutive_failures >= imap_max_consecutive_accept_failures {
				return
			}
			continue
		}
		consecutive_failures = 0
		cid := net_handle_id(conn) or { continue }
		imap_drive_connection(mut srv, cid, handler, mut env)
	}
}

// imap_drive_connection drives the PURE state machine per connection: it
// reads octets, folds them, writes what the fold says to write, calls the
// handler with each `[op]`, splices the result back in and folds again.
// Everything it knows about IMAP, it learned from the value the fold
// returned.
fn imap_drive_connection(mut srv ImapServer, cid_arg int, handler cx.Node, mut env MatchEnv) {
	// `cid` MOVES when the connection upgrades: `net:tls-accept` consumes the
	// plaintext socket and returns a new, secure one (RULED: 1421-a), so the
	// id this loop reads and writes through is rebound rather than reused.
	mut cid := cid_arg
	if srv.stopping {
		imap_write_id(cid, '* BYE Server shutting down\r\n'.bytes())
		net_close_id(cid)
		return
	}
	mut opts_items := []cx.Node{}
	if peer := imap_peer_of(cid) {
		opts_items << imap_mk('peer', [['address', peer]], [])
	}
	if srv.url.starts_with('tls://') {
		opts_items << imap_mk('tls', [['version', 'TLS1.2+'], ['cipher', '']], [])
	}
	mut state := imap_pure_call('imap-server-init', [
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
	srv.live[cid] = ''
	mut first := true
	// §3.7's timeouts. The deadline is armed per COMMAND, not per read: a
	// peer that trickles one octet per budget would otherwise renew its
	// grace forever, which is the "a command not completed in time" case
	// §3.7 names. It is re-armed only when the fold left NO partial command
	// in the buffer.
	mut budget := time.Duration(0)
	mut which := ''
	budget, which = imap_conn_budget(srv, state)
	mut deadline := time.now().add(budget)
	// §5.4's window start. The pure machine counts commands; this is the
	// `now` the window is measured against (§4).
	mut window_start := time.now()
	for {
		mut chunk := []u8{}
		if !first {
			remaining := deadline - time.now()
			if remaining <= 0 {
				imap_write_id(cid, imap_timeout_bye(which, budget).bytes())
				imap_audit_timeout(which, budget, imap_peer_of(cid) or { '' })
				break
			}
			outcome, got := imap_read_window(cid, remaining)
			if outcome == .timeout {
				imap_write_id(cid, imap_timeout_bye(which, budget).bytes())
				imap_audit_timeout(which, budget, imap_peer_of(cid) or { '' })
				break
			}
			if outcome == .closed || got.len == 0 {
				break
			}
			chunk = got.clone()
		}
		first = false
		if srv.rate_window > 0 && time.since(window_start) >= srv.rate_window {
			state = imap_state_window_rolled(state)
			window_start = time.now()
		}
		mut step := imap_pure_call('imap-server-step', [state, imap_mk_bytes(chunk)]) or { break }
		if is_err_value(step) {
			break
		}
		// A fold may need several rounds: one per outstanding `[op]`.
		for {
			state = imap_child(step, 'state') or { break }
			srv.live[cid] = imap_attr_of(state, 'mailbox')
			imap_write_step(cid, step)
			op := imap_child(step, 'op') or { break }
			// §3.6 — the handler answers `[op-result …]` or an `[err]`; a
			// PANIC becomes a tagged NO stamped CXER5814 with the operation
			// NOT performed, never a BAD, because BAD tells the client its
			// command was malformed and invites a different retry, which is
			// a lie when the fault is ours.
			result := apply_fn_value(handler, [op], mut env) or {
				mk_err(imap_code('handler'), 'E_IMAP_HANDLER_FAILED: the serve handler panicked: ${err.msg()}')
			}
			resumed := imap_state_with_result(state, result)
			next := imap_pure_call('imap-server-step', [resumed, imap_mk_bytes([])]) or { break }
			if is_err_value(next) {
				break
			}
			step = next
		}
		if imap_attr_of(step, 'action') == 'close' {
			break
		}
		if imap_attr_of(step, 'action') == 'upgrade-tls' {
			// The fold has written its tagged OK; the next octets on this
			// socket are a ClientHello (RFC 9051 §6.2.1).
			new_cid, resumed := imap_upgrade_tls(mut srv, cid) or {
				srv.live.delete(cid)
				return
			}
			srv.live.delete(cid)
			cid = new_cid
			srv.live[cid] = ''
			state = resumed
		}
		// Re-arm only when the fold consumed everything: a `[buf]` child on
		// the state IS a command still in flight, and its budget is the one
		// already running.
		next_budget, next_which := imap_conn_budget(srv, state)
		mut partial := false
		if _ := imap_child(state, 'buf') {
			partial = true
		}
		if !partial {
			budget = next_budget
			which = next_which
			deadline = time.now().add(budget)
		} else if next_which != which {
			// The phase changed under a partial command (an `IDLE` whose
			// continuation is still arriving): the governing opt changed
			// with it, and the deadline moves to the NEW budget measured
			// from the same start, never extended by the change.
			deadline = deadline.add(next_budget - budget)
			budget = next_budget
			which = next_which
		}
	}
	srv.live.delete(cid)
	net_close_id(cid)
}

// ── the low-level accept-iter engine (§3.7) ─────────────────────────────

fn imap_next_exchanges(server_id int) ?[]cx.Node {
	mut mu := imap_mu()
	mu.lock()
	mut srv := g_imap_servers[server_id] or {
		mu.unlock()
		return none
	}
	mu.unlock()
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
			if peer := imap_peer_of(cid) {
				opts_items << imap_mk('peer', [['address', peer]], [])
			}
			if srv.url.starts_with('tls://') {
				opts_items << imap_mk('tls', [['version', 'TLS1.2+'], ['cipher', '']], [])
			}
			st := imap_pure_call('imap-server-init', [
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
			b, _ := imap_conn_budget(srv, st)
			srv.active_until = time.now().add(b)
			srv.live[cid] = ''
			if ex := imap_drive_until_op(mut srv, true) {
				return [ex]
			}
			continue
		}
		if ex := imap_drive_until_op(mut srv, false) {
			return [ex]
		}
		if !srv.active_open {
			continue
		}
		return none
	}
	return none
}

fn imap_drive_until_op(mut srv ImapServer, greeting_only bool) ?cx.Node {
	mut first := greeting_only
	for {
		mut chunk := []u8{}
		if !first {
			// §3.7's timeouts on the LOW-LEVEL engine too: `accept-iter`
			// and `serve` are two entry points onto one served connection,
			// and a bound that only one of them applies is a bound a
			// deployment can step around by choosing the other verb.
			budget, which := imap_conn_budget(srv, srv.active_state)
			remaining := srv.active_until - time.now()
			if remaining <= 0 {
				imap_write_id(srv.active_conn, imap_timeout_bye(which, budget).bytes())
				imap_audit_timeout(which, budget, imap_peer_of(srv.active_conn) or { '' })
				imap_close_active(mut srv)
				return none
			}
			outcome, got := imap_read_window(srv.active_conn, remaining)
			if outcome == .timeout {
				imap_write_id(srv.active_conn, imap_timeout_bye(which, budget).bytes())
				imap_audit_timeout(which, budget, imap_peer_of(srv.active_conn) or { '' })
				imap_close_active(mut srv)
				return none
			}
			if outcome == .closed || got.len == 0 {
				imap_close_active(mut srv)
				return none
			}
			chunk = got.clone()
		}
		first = false
		step := imap_pure_call('imap-server-step', [srv.active_state, imap_mk_bytes(chunk)]) or {
			imap_close_active(mut srv)
			return none
		}
		if is_err_value(step) {
			imap_close_active(mut srv)
			return none
		}
		srv.active_state = imap_child(step, 'state') or {
			imap_close_active(mut srv)
			return none
		}
		srv.live[srv.active_conn] = imap_attr_of(srv.active_state, 'mailbox')
		imap_write_step(srv.active_conn, step)
		mut partial := false
		if _ := imap_child(srv.active_state, 'buf') {
			partial = true
		}
		if !partial {
			nb, _ := imap_conn_budget(srv, srv.active_state)
			srv.active_until = time.now().add(nb)
		}
		if op := imap_child(step, 'op') {
			ex_id := imap_next_id()
			mut ex := &ImapExchange{
				id:        ex_id
				conn_id:   srv.active_conn
				op:        op
				state:     srv.active_state
				server_id: srv.id
			}
			mut mu := imap_mu()
			mu.lock()
			g_imap_exchanges[ex_id] = ex
			mu.unlock()
			return imap_mk('imap-exchange', [['handle', '${ex_id}'], ['server', '${srv.id}']],
				[op])
		}
		if imap_attr_of(step, 'action') == 'close' {
			imap_close_active(mut srv)
			return none
		}
		if imap_attr_of(step, 'action') == 'upgrade-tls' {
			// The same upgrade `serve` performs — `accept-iter` is a
			// different WALKER over one state machine, not a second
			// protocol (§3.7).
			new_cid, resumed := imap_upgrade_tls(mut srv, srv.active_conn) or {
				srv.live.delete(srv.active_conn)
				srv.active_open = false
				srv.active_conn = 0
				return none
			}
			srv.live.delete(srv.active_conn)
			srv.active_conn = new_cid
			srv.active_state = resumed
			srv.live[new_cid] = ''
			nb, _ := imap_conn_budget(srv, srv.active_state)
			srv.active_until = time.now().add(nb)
		}
	}
	return none
}

// imap_upgrade_tls is the STARTTLS upgrade the fold asked for: the server-role
// handshake over the already-accepted socket (`net:tls-accept`, RULED: 1421-a)
// followed by the session RESUMPTION RFC 9051 §6.2.1 requires.
//
// It returns the new connection id and the resumed state, or `none` when the
// handshake failed — and a failed upgrade ends the connection, never falls
// back to cleartext, because that fallback IS the downgrade STARTTLS exists to
// prevent (§6.2). Nothing is written to the peer on failure: after the tagged
// OK the client is speaking TLS, so a cleartext diagnostic would reach it as a
// handshake error anyway.
//
// The resumed session is a FRESH `server-init` under `{upgraded: true}`, not a
// mutated one: "the server MUST discard any knowledge obtained from the
// client" is then true by construction, and `upgraded` is what keeps it from
// greeting a client that has already been greeted.
fn imap_upgrade_tls(mut srv ImapServer, cid int) ?(int, cx.Node) {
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
	if peer := imap_peer_of(new_cid) {
		opts_items << imap_mk('peer', [['address', peer]], [])
	}
	opts_items << imap_mk('tls', [['version', 'TLS1.2+'], ['cipher', '']], [])
	state := imap_pure_call('imap-server-init', [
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

fn imap_close_active(mut srv ImapServer) {
	if srv.active_open {
		srv.live.delete(srv.active_conn)
		net_close_id(srv.active_conn)
	}
	srv.active_open = false
	srv.active_conn = 0
}

// ── the three socket verbs this file needs off a net handle id ─────────

fn imap_write_id(id int, data []u8) {
	mut h := net_lookup(id) or { return }
	net_h_write(mut h, data) or {}
}

fn imap_peer_of(id int) ?string {
	h := net_lookup(id) or { return none }
	if r := h.remote {
		return r.host
	}
	return none
}
