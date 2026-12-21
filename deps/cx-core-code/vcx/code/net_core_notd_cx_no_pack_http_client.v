@[has_globals]
module code

import cx
import crypto.sha256
import io
import net
import net.unix
import net.mbedtls
import os
import sync
import time

// The mbedTLS SPKI accessor for the net.md §3.6 `pin` check — see
// cx_tls_spki.c and net_tls_peer_spki_sha256 below (#1396).
#include "cx_tls_spki.c"

fn C.cx_tls_peer_spki(ssl voidptr, out_len &usize) &u8

// net_core.v — the Ring-1 NET TRANSPORT CORE (#651/#516 I3, seam H).
//
// Split out of stdlib_net.v so the Ring-1 http CLIENT pack (§4 cli
// profile) can reach the network without importing the Ring-2 net
// pack: the socket/listener handle registry, the §4.5 SSRF /
// DNS-rebinding guard, the client-side dial primitives (tcp/tls),
// the buffered stream reads the SSE client frames off a held-open
// connection, and the shared close path. The net VERB surface
// ([$net:…], all ring=2) plus listen/accept and the datagram/unix
// transports stay in stdlib_net.v (Ring 2, cx_partition.md §2
// "http/net serve") — Ring 2 calls down into this core (§3: Ring 2
// MAY import Rings 0–1), never the other way up.
//
// Everything here moved VERBATIM from stdlib_net.v at the seam-H
// split; behavior is identical by construction.

// ── error codes (§8) — net owns CXER4500–CXER4524 ────────────────────
pub const net_err_addr_invalid = 'cx-err:CXER4500' // E_NET_ADDR_INVALID
pub const net_err_scheme_unsupported = 'cx-err:CXER4501' // E_NET_SCHEME_UNSUPPORTED
pub const net_err_resolve_nxdomain = 'cx-err:CXER4502' // E_NET_RESOLVE_NXDOMAIN
const net_err_connect_refused = 'cx-err:CXER4505' // E_NET_CONNECT_REFUSED
pub const net_err_unreachable = 'cx-err:CXER4506' // E_NET_UNREACHABLE
pub const net_err_timeout = 'cx-err:CXER4507' // E_NET_TIMEOUT (socket deadline lapsed)
pub const net_err_reset = 'cx-err:CXER4508' // E_NET_RESET
pub const net_err_tls_handshake = 'cx-err:CXER4512' // E_NET_TLS_HANDSHAKE_FAILED
pub const net_err_tls_config = 'cx-err:CXER4514' // E_NET_TLS_CONFIG
const net_err_forbidden = 'cx-err:CXER4504' // E_NET_FORBIDDEN_ADDRESS
pub const net_err_handle_closed = 'cx-err:CXER4515' // E_NET_HANDLE_CLOSED
pub const net_err_addr_in_use = 'cx-err:CXER4517' // E_NET_ADDR_IN_USE
pub const net_err_arg_invalid = 'cx-err:CXER4522' // E_NET_ARG_INVALID

// ── socket/listener handle registry (§2.1) ──────────────────────────
@[heap]
pub struct NetHandle {
pub mut:
	kind      string // 'socket' | 'listener'
	transport string // tcp | tls | udp | dtls | unix | unixgram
	state     string
	is_open   bool
	local     []NetAddr
	remote    ?NetAddr
	secure    bool
	// net.md §3.6 (cx-platform-net#9): the ALPN protocol the TLS handshake
	// selected ('' = none offered, or the server chose none) — the socket
	// element's `alpn=` and tls-info's `alpn=`.
	alpn string
	// real V-net resources (TCP stream core). nil until a live dial/listen
	// wires them; there is no fake-success placeholder — an unimplemented
	// transport returns an explicit error, never a fake handle (no-stub rule).
	conn         &net.TcpConn         = unsafe { nil }
	listener     &net.TcpListener     = unsafe { nil }
	ssl          &mbedtls.SSLConn     = unsafe { nil } // TLS socket (dial-tls / accepted tls conn); read/write route here when set
	ssl_listener &mbedtls.SSLListener = unsafe { nil } // TLS listener (listen-tls); accept() pulls SSLConns
	udp          &net.UdpConn         = unsafe { nil } // datagram socket (dial-udp / listen-udp); send/recv route here
	dtls          &mbedtls.DTLSConn     = unsafe { nil } // secured datagram socket (dial-dtls / accepted dtls peer); send/recv route here (§3.6a)
	dtls_listener &mbedtls.DTLSListener = unsafe { nil } // DTLS listener (listen-dtls); accept() does the cookie + per-peer handshake
	unix_conn     &unix.StreamConn     = unsafe { nil } // Unix-domain stream socket (dial-unix / accepted)
	unix_listener &unix.StreamListener = unsafe { nil } // Unix-domain listener (listen-unix)
	rbuf         []u8 // buffered bytes for read-line / read-all framing
	// cx-core-code#332 S4: a TLS read or write on this handle failed (not a
	// deadline lapse) — the peer may have reset it, so its close sends no
	// close_notify (a write to a reset socket raises SIGPIPE off macOS).
	tls_io_failed bool
	eof          bool // peer half-closed (read side at EOF)
	// §3.7 read deadline (#56). >0 = a configured per-read-operation budget in
	// ms, applied to the TCP conn as an absolute deadline armed at the start of
	// each read op (net_arm_read_deadline); 0 = none (block per transport
	// default). Set from dial opts `{read-deadline}` and/or set-deadline. A
	// lapse surfaces CXER4507 on the read-until-EOF forms (read-all / read-line /
	// line-iter); the bounded read-bytes / read-exact return a short read.
	read_deadline_ms i64
	// #1790: the ABSOLUTE deadline net_arm_read_deadline armed for the read
	// operation under way on a TLS socket (time.unix(0) = none). mbedTLS owns
	// that read path, so the deadline cannot be set on the socket as it is
	// for TCP; net_h_read applies it to each TLS read instead (net_tls_bound_read).
	tls_read_deadline time.Time
	// cx-core-code#97: an ABSOLUTE read deadline set on the handle (net.md
	// §3.7 `read-at`; time.unix(0) = none) — the instant every later read
	// lapses at, beside the per-operation read_deadline_ms. When set it wins:
	// net_arm_read_deadline arms it unchanged for each read, and its lapse is
	// the same `.timeout` (CXER4507 on the read-until-EOF forms) a relative
	// deadline's is. Set and cleared by net's set-deadline.
	read_deadline_at time.Time = time.unix(0)
	timed_out        bool // transient: the last read-until-EOF pull lapsed the deadline (line-iter signal)
	// §3.4/§3.7 line-terminator (rev-4 H4 — a REAL option, not a phantom):
	// what write-line appends. 'auto'/'lf' → LF; 'crlf' → CRLF (the framing
	// the text protocols — NATS, SMTP, HTTP — require). read-line strips
	// either regardless. Stream-only; set via set-opt {line-terminator}.
	line_term string = 'auto'
	consumed     bool // single-use stream walked once (http SSE sse-events → CXER0105 on a second walk)
	is_sse_stream bool // this connection backs a server-side http SSE stream (counts against http_open_sse_streams)
	// cx-core-code#147: the client read side's live state, read by http-client's sse-state.
	// sse_partial holds the field lines of a frame a read deadline cut (they finish on the next
	// read, never delivered as a whole event); sse_heartbeats counts the comment-only frames
	// consumed since connect; sse_last_id is the id of the last event delivered.
	sse_partial       []string
	sse_partial_bytes int
	// cx-core-code#333: a read on this handle ended in an error that is neither
	// a deadline lapse nor a clean end — a reset, a socket error, or a TLS
	// stream closed with no close_notify (io.Eof from the TLS layer; a TLS read
	// of 0 after close_notify is the clean end). Set by net_h_read_step, which
	// still reports such a read as `.eof`; the sse client reads it to tell a
	// stream cut by a reset from one that ended.
	read_failed bool
	sse_heartbeats    i64
	sse_last_id       string
	// cx-core-code#148: the ws client's live state, read by http-client's ws-state.
	// ws_close_code is the code of the peer's Close frame (-1 none yet; 1005 a Close
	// with no code); ws_heartbeats counts the pings and pongs consumed since connect;
	// ws_walk is the fragment state of a message a bounded receive's deadline cut.
	ws_close_code int = -1
	ws_heartbeats i64
	// cx-core-code#377: a ws / sse CLIENT session (set where its [ws-conn role=client] /
	// [sse-source] value is built). Its close keeps the three counters ws-state / sse-state
	// read after close (net_session_keep); every other handle's close keeps nothing.
	keeps_session bool
	ws_walk       WsWalkState
}

__global (
	// cx-core-code#138: the locked table (handle_registry.v), allocated in code's init()
	// before any thread exists — `[par k]` workers register and look up NetHandles concurrently.
	g_net_reg &HandleRegistry
	// cx-core-code#377: the one thing a close keeps — a ws / sse client session's counters
	// (net_session_keep), sorted by id. A closed socket or listener keeps nothing: its id
	// answers as an unknown one, and its address snapshot travels on its value.
	g_net_sessions &NetSessions
)

// net_reg_init allocates this file's registries; called once from code's init().
fn net_reg_init() {
	g_net_reg = new_handle_registry()
	g_net_sessions = &NetSessions{
		mu: sync.new_mutex()
	}
}

// NetSessionRec is what a closed ws / sse client session still answers (ws-state close= /
// heartbeats=, sse-state heartbeats= / last-event-id=): 32 bytes and the last id's text.
struct NetSessionRec {
	id         int
	close_code int
	heartbeats i64
	last_id    string
}

@[heap]
struct NetSessions {
mut:
	mu   &sync.Mutex = unsafe { nil }
	recs []NetSessionRec
}

// net_session_index answers the position of id in recs, or where it would go.
fn net_session_index(recs []NetSessionRec, id int) int {
	mut lo := 0
	mut hi := recs.len
	for lo < hi {
		mid := (lo + hi) / 2
		if recs[mid].id < id {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// net_session_keep records a closing client session's counters, when any has moved (a
// session that saw no Close, no heartbeat and no event id answers as an unknown id does).
fn net_session_keep(id int, h &NetHandle) {
	hb := if h.ws_heartbeats != 0 { h.ws_heartbeats } else { h.sse_heartbeats }
	if h.ws_close_code < 0 && hb == 0 && h.sse_last_id == '' {
		return
	}
	mut ss := g_net_sessions
	ss.mu.lock()
	i := net_session_index(ss.recs, id)
	if i >= ss.recs.len || ss.recs[i].id != id {
		ss.recs.insert(i, NetSessionRec{
			id:         id
			close_code: h.ws_close_code
			heartbeats: hb
			last_id:    h.sse_last_id
		})
	}
	ss.mu.unlock()
}

// net_session_lookup answers a closed client session as a closed handle carrying its
// counters (a fresh value each time: nothing is written back), or none.
fn net_session_lookup(id int) ?&NetHandle {
	mut ss := g_net_sessions
	ss.mu.lock()
	i := net_session_index(ss.recs, id)
	if i >= ss.recs.len || ss.recs[i].id != id {
		ss.mu.unlock()
		return none
	}
	r := ss.recs[i]
	ss.mu.unlock()
	return &NetHandle{
		kind:           'socket'
		state:          'closed'
		is_open:        false
		eof:            true
		ws_close_code:  r.close_code
		ws_heartbeats:  r.heartbeats
		sse_heartbeats: r.heartbeats
		sse_last_id:    r.last_id
	}
}

// ── §4.5 SSRF / DNS-rebinding core (pure) ───────────────────────────
// The canonicalize + deny-set classifier the dial/send-to guard composes
// (net.md §4.5). Pure + total: classify any textual IP. The override (literal-IP
// / localhost grant bypass) and candidate pinning live in the gated dial path.

// net_canonicalize_ip normalizes a resolved candidate before classification:
// strips zone ids (%en0) + brackets, and unwraps IPv4-mapped/compatible IPv6
// (::ffff:a.b.c.d / ::a.b.c.d) to the embedded IPv4 — so ::ffff:169.254.169.254
// classifies as 169.254.169.254 (rev-4 M8).
pub fn net_canonicalize_ip(raw string) string {
	mut s := raw.trim_space()
	if z := s.index('%') {
		s = s[..z]
	}
	s = s.trim('[]')
	low := s.to_lower()
	if low.starts_with('::ffff:') {
		tail := s[7..]
		if tail.contains('.') {
			return tail
		}
	}
	if low.starts_with('::') && s.len > 2 && s[2..].contains('.') {
		return s[2..]
	}
	return s
}

// net_ipv4_in_deny classifies an IPv4 literal against the mandatory deny set
// (loopback/link-local/private/CGNAT/this-host, §4.5).
fn net_ipv4_in_deny(ip string) bool {
	parts := ip.split('.')
	if parts.len != 4 {
		return false
	}
	a := parts[0].int()
	b := parts[1].int()
	return match true {
		a == 0 { true } // 0.0.0.0/8 this-host
		a == 127 { true } // loopback 127.0.0.0/8
		a == 10 { true } // private 10.0.0.0/8
		a == 172 && b >= 16 && b <= 31 { true } // private 172.16.0.0/12
		a == 192 && b == 168 { true } // private 192.168.0.0/16
		a == 169 && b == 254 { true } // link-local 169.254.0.0/16 (incl. metadata)
		a == 100 && b >= 64 && b <= 127 { true } // CGNAT 100.64.0.0/10
		else { false }
	}
}

// net_ip_in_deny_set reports whether a (canonicalized) IP is in the mandatory
// §4.5 deny set — loopback, link-local, private, CGNAT, ULA, this-host.
pub fn net_ip_in_deny_set(raw string) bool {
	ip := net_canonicalize_ip(raw)
	if ip.contains('.') && !ip.contains(':') {
		return net_ipv4_in_deny(ip)
	}
	low := ip.to_lower()
	if low == '::1' || low == '::' {
		return true // loopback / this-host
	}
	// link-local fe80::/10 → fe80..febf
	if low.starts_with('fe8') || low.starts_with('fe9') || low.starts_with('fea')
		|| low.starts_with('feb') {
		return true
	}
	// ULA fc00::/7 → fc.. / fd..
	if low.starts_with('fc') || low.starts_with('fd') {
		return true
	}
	return false
}

pub fn net_register(h &NetHandle) int {
	return g_net_reg.add(voidptr(h))
}

pub fn net_lookup(id int) ?&NetHandle {
	p := g_net_reg.get(id)
	if p == unsafe { nil } {
		// a closed id answers as an unknown one, a closed client session its counters
		// (cx-core-code#377)
		return net_session_lookup(id)
	}
	return unsafe { &NetHandle(p) }
}

// net_set_read_deadline_id arms a per-read-operation deadline (ms) on the handle
// identified by `id` (the daemon's per-connection read timeout, #187). Each
// subsequent read op applies it via net_arm_read_deadline, so a client that
// trickles or stalls a body cannot hold a worker indefinitely. 0 clears it.
pub fn net_set_read_deadline_id(id int, ms i64) {
	mut h := net_lookup(id) or { return }
	h.read_deadline_ms = if ms > 0 { ms } else { 0 }
}

// ── address model (§2.2) ────────────────────────────────────────────
pub struct NetAddr {
pub mut:
	host   string // host / IP literal (empty for unix)
	port   int    // -1 when absent (unix)
	family string // ipv4 | ipv6 | unix
	zone   string // IPv6 zone id (e.g. en0), or ''
	path   string // unix / unix-abstract path (else '')
	scheme string // tcp | tls | udp | dtls | unix | unix-abstract | ''
}

// net_handle_id reads the integer handle id off a [socket …]/[listener …]
// element's `fd` (or `handle`) attribute.
pub fn net_handle_id(n cx.Node) ?int {
	if n.is_element() {
		n_el := n.element()
		for a in n_el.attrs {
			if a.name == 'fd' || a.name == 'handle' {
				return int(cx.scalar_value_str_public(a.value).int())
			}
		}
	}
	return none
}

// net_pollable_fd_id resolves a REGISTRY HANDLE ID to the OS descriptor that
// poll(2) can wait on, or `none` when the handle owns no pollable descriptor
// (closed, or a transport with no socket behind it yet).
//
// WHY THIS EXISTS (#852). Every handle this module hands to CX carries its
// REGISTRY ID in `fd=` — `net_register` returns `next_id++`, not a descriptor.
// That is true of `[socket]`, `[exchange]`, `[http-server]` and
// `[sse-source]` alike; `http_server_handle_fd`'s own comment says "handle id
// `fd`". The one exception in the tree is `[std-stream fd=0|1|2]`, which is a
// real descriptor because it never went through this registry.
//
// So a caller that wants to POLL a handle cannot use the `fd=` value. #852
// was filed against `[sse-source]` because that is where a consumer noticed,
// but `term:select` was polling the id for every source kind — with the first
// two connections in any process landing on 1 and 2, which are stdout and
// stderr. Nothing errored; the arm simply never fired.
//
// Exposing the raw descriptor in `fd=` instead was the other option and is
// worse: it would put an OS descriptor the runtime owns into the CX surface,
// invite user code to operate on it behind the runtime's back, and leave the
// same attribute name meaning a descriptor on some handles and an id on
// others. Resolving here keeps the surface as it is and keeps the descriptor
// inside the runtime.
//
// TLS CAVEAT, stated because it is real and not fixable here: for a secured
// stream, socket-readable is not the same question as frame-available —
// mbedTLS can hold already-decrypted plaintext with nothing left on the
// socket. A poll on this descriptor can therefore miss a record that is
// already buffered. A select loop with a `timeout:` recovers on the next
// tick; an untimed one can wait behind a buffered frame. Refusing TLS sources
// outright would be worse (it takes https SSE from broken-silently to
// unsupported), so the descriptor is resolved and the limit is documented.
pub fn net_pollable_fd_id(id int) ?int {
	h := net_lookup(id) or { return none }
	if !h.is_open {
		return none
	}
	if h.conn != unsafe { nil } {
		return h.conn.sock.handle
	}
	if h.ssl != unsafe { nil } {
		return h.ssl.handle
	}
	if h.udp != unsafe { nil } {
		return h.udp.sock.handle
	}
	if h.dtls != unsafe { nil } {
		return h.dtls.handle
	}
	if h.unix_conn != unsafe { nil } {
		return h.unix_conn.sock.handle
	}
	if h.listener != unsafe { nil } {
		return h.listener.sock.handle
	}
	if h.unix_listener != unsafe { nil } {
		return h.unix_listener.sock.handle
	}
	return none
}

// ── real TCP stream core (V `net`) ───────────────────────────────────
// dial/read/write/close perform real syscalls and store the live V conn on
// the handle; the conformance is the real loopback round-trip (net.md §10).

// net_join_host_port formats host:port, bracketing an IPv6 literal.
pub fn net_join_host_port(host string, port int) string {
	if host.contains(':') {
		return '[${host}]:${port}'
	}
	return '${host}:${port}'
}

// net_is_ip_literal reports whether s is a literal IPv4/IPv6 (not a hostname).
fn net_is_ip_literal(s string) bool {
	if s.contains(':') {
		return true
	}
	parts := s.split('.')
	if parts.len != 4 {
		return false
	}
	for p in parts {
		if p == '' {
			return false
		}
		for ch in p {
			if ch < `0` || ch > `9` {
				return false
			}
		}
	}
	return true
}

// net_spec_split splits a grant spec into (host, port-or-empty): "host:port",
// "[v6]:port", or bare "host".
pub fn net_spec_split(spec string) (string, string) {
	s := spec
	if s.starts_with('[') {
		if close := s.index(']') {
			host := s[1..close]
			after := s[close + 1..]
			if after.starts_with(':') {
				return host, after[1..]
			}
			return host, ''
		}
	}
	if li := s.last_index(':') {
		tail := s[li + 1..]
		mut numeric := tail.len > 0
		for ch in tail {
			if ch < `0` || ch > `9` {
				numeric = false
				break
			}
		}
		if numeric {
			return s[..li], tail
		}
	}
	return s, ''
}

// net_spec_matches reports whether a grant spec admits host:port (exact host or
// *.suffix glob; a spec without a port matches any port).
fn net_spec_matches(spec string, host string, port int) bool {
	sh, sp := net_spec_split(spec)
	if sh != host {
		if sh.starts_with('*.') {
			if !host.ends_with(sh[1..]) {
				return false
			}
		} else if sh != '*' {
			return false
		}
	}
	if sp != '' && sp != port.str() {
		return false
	}
	return true
}

// net_override_allows reports whether a grant bypasses the §4.5 deny set for a
// candidate: a spec host that is a literal IP equal to the candidate, or
// `localhost` for a loopback candidate. A hostname grant never overrides (the
// DNS-rebinding defense).
fn net_override_allows(specs []string, cand string) bool {
	cand_loopback := cand == '::1' || cand.starts_with('127.')
	for spec in specs {
		sh, _ := net_spec_split(spec)
		if net_is_ip_literal(sh) && net_canonicalize_ip(sh) == cand {
			return true
		}
		if sh == 'localhost' && cand_loopback {
			return true
		}
	}
	return false
}

// net_deny_matches reports whether any SCOPED `[?with-caps [deny net SPEC]]`
// covers host:port (#1332). Same matcher as the grant scope — one glob rule
// for both directions, so a deny cannot mean something a grant does not.
fn net_deny_matches(denies []string, host string, port int) bool {
	for spec in denies {
		if net_spec_matches(spec, host, port) {
			return true
		}
	}
	return false
}

// net_deny_err is the CXER0271 for a scoped deny. Distinct wording from
// cap_deny's "none granted": the capability IS granted here, the enclosing
// narrowing took this host out of it, and the message has to name the host
// (security.md §3 / §4 actionable error).
fn net_deny_err(host string, port int) cx.Node {
	return mk_err(cap_denied_code, 'E_CAP_DENIED: net to ${host}:${port} is denied by an enclosing [?with-caps [deny net …]] narrowing')
}

// net_ssrf_check runs the §4.5 guard for an outbound connect and PINS ONE
// candidate — the first admitted one. It is the single-address form kept for
// the dials that take one address (net:dial, send-to and the component
// transports); the http client dials net_ssrf_check_all's whole list.
pub fn net_ssrf_check(host string, port int) (string, ?cx.Node) {
	cands, derr := net_ssrf_check_all(host, port)
	if e := derr {
		return '', e
	}
	return cands[0], none
}

// net_ssrf_check_all runs the §4.5 guard for an outbound connect: resolve host →
// candidates, canonicalize, (1) capability host match, (2) deny-set + literal-IP/
// localhost override, and returns EVERY admitted candidate in the resolver's
// order (never empty when there is no error). net.md §4.4 has the dial try
// the candidates in that order; §4.5 pins the one that connects for the
// connection's lifetime (no re-resolve). A candidate the grant does not admit
// is never in the list, so a fallback cannot reach an address the guard
// refused (#1776). Denial → CXER0271 (no admitting grant) or CXER4504
// (resolves only into denied ranges with no override).
pub fn net_ssrf_check_all(host string, port int) ([]string, ?cx.Node) {
	specs := cap_net_specs()
	bare := cap_net_is_all()
	// Deny-first (security.md §4): a scoped deny refuses BEFORE resolution,
	// so a denied host is not even looked up.
	denies := cap_net_denied_specs()
	if denies.len > 0 && net_deny_matches(denies, host, port) {
		return []string{}, net_deny_err(host, port)
	}
	addrs := net.resolve_addrs(net_join_host_port(host, port), .unspec, .tcp) or {
		return []string{}, mk_err(net_err_resolve_nxdomain, 'E_NET_RESOLVE_NXDOMAIN: resolve ${host}: ${err.msg()}')
	}
	mut admitted := []string{}
	mut saw_denied := false
	private_ok := cap_private_range_allowed()
	for ad in addrs {
		cand := net_canonicalize_ip(net_strip_port(ad.str()))
		// …and again on EVERY resolved candidate, so a name cannot be rebound
		// onto a denied address (the rebinding defense the grant path runs).
		// Every candidate is now a possible dial target, so a scoped deny on
		// any one of them refuses the connect, wherever it sits in the order.
		if denies.len > 0 && net_deny_matches(denies, cand, port) {
			return []string{}, net_deny_err(host, port)
		}
		if cand in admitted {
			continue
		}
		if private_ok {
			// the L104 private-range-policy field (set only by the --allow-all
			// opt-out): it bypasses the §4.5 deny-set entirely, so outbound to
			// loopback / private ranges is permitted (#47 — "--allow-all" must
			// mean all). A merely unscoped bare --allow-net does NOT bypass it
			// (below): the deny-set is the secure default for any net grant
			// absent a literal-IP scope.
			admitted << cand
			continue
		}
		if !bare {
			// scoped grant — step-1 host match (program host or resolved IP)
			mut ok := false
			for spec in specs {
				if net_spec_matches(spec, host, port) || net_spec_matches(spec, cand, port) {
					ok = true
					break
				}
			}
			if !ok {
				continue
			}
		}
		// §4.5 deny-set + literal-IP/localhost override. Applies to bare
		// --allow-net (no override spec → private/loopback denied) AND to
		// scoped grants (a public-host scope cannot be rebound to a private IP).
		if net_ip_in_deny_set(cand) {
			if !net_override_allows(specs, cand) {
				saw_denied = true
				continue
			}
		}
		admitted << cand
	}
	if admitted.len > 0 {
		return admitted, none
	}
	if saw_denied {
		return []string{}, mk_err(net_err_forbidden, 'E_NET_FORBIDDEN_ADDRESS: ${host}:${port} resolves into a denied range with no admitting literal-IP/localhost grant (§4.5)')
	}
	return []string{}, cap_deny('net', '${host}:${port}')
}

// net_dial_all_refused is the IError code net_dial_tcp_candidates fails with
// when EVERY attempt was refused (§8 CXER4505); any other total failure
// carries 0 and maps to CXER4506.
const net_dial_all_refused = 4505

// net_he_stagger is net.md §4.4's Happy-Eyeballs stagger (RFC 8305 §5): the
// next candidate is dialled when the attempts in flight have not answered
// within it — or at once when one fails. A variable (not a const) so a V test
// can widen it to make a race deterministic.
__global net_he_stagger = time.Duration(250 * time.millisecond)

// net_he_max_inflight is §4.4's "≤2 concurrent".
const net_he_max_inflight = 2

// NetHeDialFn is one attempt's connect. net_he_dial_hook is nil in every build
// and the attempt calls net.dial_tcp; a V test sets it to time a connect it
// controls (a black-holed first candidate) without a network that drops SYNs.
type NetHeDialFn = fn (addr string) !&net.TcpConn

__global net_he_dial_hook = NetHeDialFn(unsafe { nil })

struct NetDialAttempt {
	idx     int
	ok      bool
	conn    &net.TcpConn = unsafe { nil }
	reason  string
	refused bool
}

fn net_he_attempt(addr string, idx int, ch chan NetDialAttempt) {
	conn := net_he_dial(addr) or {
		reason, refused := net_dial_failure_reason(err)
		ch <- NetDialAttempt{
			idx:     idx
			reason:  reason
			refused: refused
		}
		return
	}
	ch <- NetDialAttempt{
		idx:  idx
		ok:   true
		conn: conn
	}
}

fn net_he_dial(addr string) !&net.TcpConn {
	if !isnil(net_he_dial_hook) {
		return net_he_dial_hook(addr)
	}
	return net.dial_tcp(addr)
}

// net_he_reap closes the connection of every attempt still in flight when a
// winner was chosen ("first wins + cancels others"): a blocking connect cannot
// be interrupted, so its answer is awaited off the dialling thread and a late
// success is closed, never handed out.
fn net_he_reap(ch chan NetDialAttempt, n int) {
	for _ in 0 .. n {
		r := <-ch
		if r.ok && r.conn != unsafe { nil } {
			mut c := r.conn
			c.close() or {}
		}
	}
}

// net_he_audit records one dial attempt's outcome on the effects-trace
// witness channel under the `audit:` prefix (net.md §4.4 "each attempt an
// audit event"; the channel RULED: 1085-c, as smtp and imap record theirs).
fn net_he_audit(addr string, outcome string) {
	effects_trace_note('audit', 'net/dial-attempt: ${addr} ${outcome} (net.md §4.4)')
}

// net_dial_tcp_candidates dials the §4.5-admitted candidates (net_ssrf_check_all,
// the resolver's order — RFC 6724's, as getaddrinfo sorts them) by net.md §4.4's
// Happy Eyeballs (RFC 8305): the first is dialled at once; the next starts when
// every attempt in flight has gone net_he_stagger (250 ms) without an answer, or
// as soon as one fails; never more than two are in flight; the first connection
// that opens wins and every attempt still in flight is abandoned (its late
// connection closed). So `localhost` whose first answer is refused still
// reaches a server on its second (#1776), and a first candidate that black-holes
// costs 250 ms, not the platform's connect timeout (cx-core-code#59). Each
// attempt's outcome is an audit event. On total failure the error names EVERY
// address tried with its reason, in the order tried, and its code() says
// whether every attempt was refused. The address that connected comes back
// beside the connection: it is the one §4.5 pins for the connection.
pub fn net_dial_tcp_candidates(cands []string, port int) !(&net.TcpConn, string) {
	if cands.len == 0 {
		return error('no admitted address to dial')
	}
	ch := chan NetDialAttempt{cap: cands.len}
	addrs := cands.map(net_join_host_port(it, port))
	mut reasons := []string{len: cands.len}
	mut next := 0
	mut inflight := 0
	mut all_refused := true
	for {
		if inflight == 0 {
			if next >= cands.len {
				break
			}
			spawn net_he_attempt(addrs[next], next, ch)
			next++
			inflight++
		}
		mut got := NetDialAttempt{
			idx: -1
		}
		if inflight < net_he_max_inflight && next < cands.len {
			select {
				r := <-ch {
					got = r
				}
				net_he_stagger {
					// the stagger lapsed with no answer: start the next one beside it
					net_he_audit(addrs[next], 'started after the ${net_he_stagger.milliseconds()} ms stagger')
					spawn net_he_attempt(addrs[next], next, ch)
					next++
					inflight++
					continue
				}
			}
		} else {
			got = <-ch
		}
		inflight--
		if got.ok {
			net_he_audit(addrs[got.idx], 'connected')
			for i in 0 .. next {
				if i != got.idx && reasons[i] == '' {
					net_he_audit(addrs[i], 'abandoned: another candidate connected first')
				}
			}
			if inflight > 0 {
				spawn net_he_reap(ch, inflight)
			}
			return got.conn, cands[got.idx]
		}
		reasons[got.idx] = got.reason
		net_he_audit(addrs[got.idx], 'failed: ${got.reason}')
		if !got.refused {
			all_refused = false
		}
		// a failure starts the next candidate at once (RFC 8305 §5), whatever is
		// left of the stagger
		if inflight > 0 && inflight < net_he_max_inflight && next < cands.len {
			spawn net_he_attempt(addrs[next], next, ch)
			next++
			inflight++
		}
	}
	mut tried := []string{}
	for i, a in addrs {
		tried << '${a}: ${reasons[i]}'
	}
	return error_with_code('no resolved address accepted the connection; tried ${tried.join('; ')}',
		if all_refused { net_dial_all_refused } else { 0 })
}

// net_dial_failure_reason reads ONE literal-address net.dial_tcp failure: the
// errno V's socket layer carries in its text ("socket error: 61") becomes the
// platform's own words, and a refusal is judged by that errno — the prose of
// V's message never says "refused" for ECONNREFUSED, which is how a refused
// connect used to read as CXER4506 (unreachable).
fn net_dial_failure_reason(e IError) (string, bool) {
	msg := e.msg()
	if i := msg.index('socket error: ') {
		digits := msg[i + 'socket error: '.len..].all_before(';').all_before('\n').trim_space()
		n := digits.int()
		if n > 0 && digits == n.str() {
			return '${os.posix_get_error_msg(n)} (errno ${n})', n == C.ECONNREFUSED
				|| msg.to_lower().contains('refused')
		}
	}
	mut why := msg.trim_space()
	if why.contains('\n') {
		// V's multi-address report: the last "\t<addr>: <why>" line is ours.
		why = why.all_after_last('\n').trim_space()
		if why.contains(': ') {
			why = why.all_after(': ')
		}
	}
	return why, msg.to_lower().contains('refused')
}

// net_dial_err maps a net_dial_tcp_candidates failure to the §8 code.
fn net_dial_err_code(e IError) string {
	return if e.code() == net_dial_all_refused { net_err_connect_refused } else { net_err_unreachable }
}

// net_grant_check_name enforces the `net` grant on a host this process
// will NOT dial itself — the TARGET of a request that goes out through a
// forward proxy (RULED: 1396-a §4). There is no address to pin, because
// the PROXY resolves the name and opens the socket; running the §4.5
// resolve-and-pin guard here would refuse CXER4502 on exactly the
// deployment the proxy exists for — an internal IdP whose name resolves
// only on the far side of the egress. So the grant is enforced by NAME,
// which is what a scoped `--allow-net=idp.internal` says anyway, and the
// proxy's own dial still goes through the full guard.
pub fn net_grant_check_name(host string, port int) ?cx.Node {
	denies := cap_net_denied_specs()
	if denies.len > 0 && net_deny_matches(denies, host, port) {
		return net_deny_err(host, port)
	}
	if cap_private_range_allowed() || cap_net_is_all() {
		return none
	}
	for spec in cap_net_specs() {
		if net_spec_matches(spec, host, port) {
			return none
		}
	}
	return cap_deny('net', '${host}:${port}')
}

// net_dial_tcp_real dials ONE address, a.host (already §4.5-pinned by the
// caller).
pub fn net_dial_tcp_real(a NetAddr, opts cx.Node) cx.Node {
	return net_dial_tcp_real_any([a.host], a, opts)
}

// net_dial_tcp_real_any dials the §4.5-admitted candidates of a.host
// (net_ssrf_check_all) in order and wraps the first connection that opens
// (net.md §4.4, #1776); the handle records the candidate that connected.
pub fn net_dial_tcp_real_any(cands []string, a0 NetAddr, opts cx.Node) cx.Node {
	conn, chosen := net_dial_tcp_candidates(cands, a0.port) or {
		return mk_err(net_dial_err_code(err), 'E_NET: connect ${net_join_host_port(a0.host, a0.port)}: ${err.msg()}')
	}
	mut a := a0
	a.host = chosen
	// §3.2 dial opt `read-deadline` (#56): a per-read-operation budget (ms),
	// honored by read-line / read-all / line-iter. Stored on the handle and
	// armed per read; set-deadline can later update or clear it.
	rd_ms := net_map_get_ms(opts, 'read-deadline') or { i64(0) }
	mut h := &NetHandle{
		kind:             'socket'
		transport:        'tcp'
		state:            'open'
		is_open:          true
		local:            net_own_end(conn.addr() or { net.Addr{} }, a.scheme)
		remote:           net_peer_end(conn.peer_addr() or { net.Addr{} }, a.scheme)
		conn:             conn
		read_deadline_ms: rd_ms
	}
	id := net_register(h)
	return net_socket_element(id, h)
}

// net_end_of answers the §2.2 address of one end of a connected socket, as the socket
// layer reports it (getsockname / getpeername), or none when it cannot (cx-platform-net#34).
pub fn net_end_of(ad net.Addr, scheme string) ?NetAddr {
	port := ad.port() or { return none }
	fam := if ad.family() == .ip6 { 'ipv6' } else { 'ipv4' }
	return NetAddr{
		host:   net_strip_port(ad.str())
		port:   int(port)
		family: fam
		scheme: scheme
	}
}

// net_own_end answers a connected socket's local-addr (net.md §3): its OWN end. Before
// cx-platform-net#34 a dialed socket answered the address it dialed — the peer's.
pub fn net_own_end(ad net.Addr, scheme string) []NetAddr {
	if e := net_end_of(ad, scheme) {
		return [e]
	}
	return []NetAddr{}
}

// net_peer_end answers a connected socket's remote-addr (net.md §3): the peer.
pub fn net_peer_end(ad net.Addr, scheme string) ?NetAddr {
	return net_end_of(ad, scheme)
}

// net_mut_handle resolves the registry handle for a [socket]/[listener] arg.
pub fn net_mut_handle(n cx.Node) ?&NetHandle {
	id := net_handle_id(n) or { return none }
	h := net_lookup(id) or { return none }
	// §3.6 — a socket CONSUMED by a TLS upgrade (`tls-accept`) owns nothing:
	// the descriptor moved to the secure socket the upgrade returned. Every
	// later op on the consumed handle is CXER4515, which is what returning
	// `none` here means to every caller. `close` does not come through this
	// reader (it resolves the id directly), so closing a consumed handle stays
	// the idempotent no-op §3.7 promises.
	if h.state == 'consumed' {
		return none
	}
	return h
}

// net_tls_mark_failed records a failed TLS read or write on `h` (not a
// deadline lapse: the connection is intact after one), so net_close_id sends
// no close_notify on it (cx-core-code#332 S4).
fn net_tls_mark_failed(mut h NetHandle, err IError) {
	if err.code() == net.err_timed_out_code || err.code() == net_tls_ssl_timeout {
		return
	}
	h.tls_io_failed = true
}

// net_tls_close_notify sends the TLS close_notify alert on `ssl` before its
// close (cx-core-code#332), best effort: the result is ignored. It sends
// nothing when the socket holds a pending error (the peer reset it), and on
// macOS the socket is first set SO_NOSIGPIPE (an accepted TLS socket is not),
// so a write to a gone peer is an EPIPE, never a SIGPIPE; on Linux V's
// mbedtls_net_send writes with MSG_NOSIGNAL (cx-home/v#110, V 38eb1f71fa;
// cx-core-code#335 removed the SIGPIPE handler swap that stood in for it).
pub fn net_tls_close_notify(mut ssl mbedtls.SSLConn) {
	if !ssl.opened || ssl.handle <= 0 {
		return
	}
	$if macos {
		one := 1
		C.setsockopt(i32(ssl.handle), i32(C.SOL_SOCKET), i32(C.SO_NOSIGPIPE), voidptr(&one),
			u32(sizeof(int)))
	}
	mut soerr := 0
	mut sl := u32(sizeof(int))
	C.getsockopt(i32(ssl.handle), i32(C.SOL_SOCKET), i32(C.SO_ERROR), voidptr(&soerr), &sl)
	if soerr != 0 {
		return
	}
	ssl.close_notify()
}

// net_close_id closes the handle bound to `id` (idempotent, §3.7). Shared by
// `net-close` and by cross-module closers (the http server closes a connection
// after writing the final response). Tears down whichever transport the handle
// carries and flips it to state="closed".
pub fn net_close_id(id int) {
	mut h := net_lookup(id) or { return }
	if h.is_sse_stream && h.is_open {
		// release this stream's slot against the §3.6 max-streams bound.
		h.is_sse_stream = false
		http_sse_stream_closed()
	}
	if h.ssl != unsafe { nil } {
		// cx-core-code#332: close_notify first, so a peer reading an unframed
		// stream to its end sees a clean end, not a truncation — unless a read
		// or write on it failed (S4: the peer may have reset it)
		if !h.tls_io_failed {
			net_tls_close_notify(mut h.ssl)
		}
		h.ssl.close() or {}
		h.ssl = unsafe { nil }
	}
	if h.conn != unsafe { nil } {
		h.conn.close() or {}
		h.conn = unsafe { nil }
	}
	if h.listener != unsafe { nil } {
		h.listener.close() or {}
		h.listener = unsafe { nil }
	}
	if h.ssl_listener != unsafe { nil } {
		h.ssl_listener.shutdown() or {}
		h.ssl_listener = unsafe { nil }
	}
	if h.udp != unsafe { nil } {
		h.udp.close() or {}
		h.udp = unsafe { nil }
	}
	if h.dtls != unsafe { nil } {
		h.dtls.close() or {}
		h.dtls = unsafe { nil }
	}
	if h.dtls_listener != unsafe { nil } {
		h.dtls_listener.shutdown() or {}
		h.dtls_listener = unsafe { nil }
	}
	if h.unix_conn != unsafe { nil } {
		h.unix_conn.close() or {}
		h.unix_conn = unsafe { nil }
	}
	if h.unix_listener != unsafe { nil } {
		h.unix_listener.close() or {}
		h.unix_listener = unsafe { nil }
	}
	h.is_open = false
	h.state = 'closed'
	// cx-core-code#377: the id leaves the registry and the process keeps nothing of it. Before,
	// it stayed there for the life of the process with its read buffer and socket objects — a
	// served daemon kept ~5-7 KB a connection it accepted and closed. What net.md keeps
	// readable after close travels on the handle's value (net_socket_element's address
	// snapshot); a client session keeps its counters (net_session_keep), stored before the
	// live entry goes, so a lookup in between finds one of the two.
	if g_net_reg.get(id) != unsafe { nil } {
		if h.keeps_session {
			net_session_keep(id, h)
		}
		g_net_reg.remove(id)
	}
}

// net_read_line_buf reads one CRLF/LF-terminated line off the handle's buffered
// stream, returning the line WITHOUT the terminator. Returns none either at a
// clean EOF (no buffered bytes left) OR when a configured read deadline lapsed
// before a full line — the two are distinguished by `h.timed_out`, which the
// line-iter walk reads to raise CXER4507 (#56). Shared by the http server's
// request-line/header reader (no deadline → never flags timed_out).
pub fn net_read_line_buf(mut h NetHandle) ?string {
	h.timed_out = false
	net_arm_read_deadline(mut h)
	for {
		for i in 0 .. h.rbuf.len {
			if h.rbuf[i] == `\n` {
				line := h.rbuf[..i].clone()
				h.rbuf = h.rbuf[i + 1..].clone()
				mut s := line.bytestr()
				if s.ends_with('\r') {
					s = s#[..-1]
				}
				return s
			}
		}
		if h.eof {
			if h.rbuf.len == 0 {
				return none
			}
			s := h.rbuf.bytestr()
			h.rbuf = []u8{}
			return s
		}
		mut tmp := []u8{len: 4096}
		kind, n := net_h_read_step(mut h, mut tmp)
		if kind == .timeout {
			// Deadline lapsed before a full line — flag it (the caller surfaces
			// CXER4507) and stop. Buffered bytes, if any, remain for a later read;
			// the connection is NOT marked eof (the peer hasn't closed).
			h.timed_out = true
			return none
		}
		if kind == .eof {
			h.eof = true
			continue
		}
		h.rbuf << tmp[..n]
	}
	return none
}

// net_read_exact_buf reads exactly `n` bytes (or fewer at EOF) off the buffered
// stream. Shared by the http server's Content-Length body read.
pub fn net_read_exact_buf(mut h NetHandle, n int) []u8 {
	for h.rbuf.len < n && !h.eof {
		mut tmp := []u8{len: 4096}
		rd := net_h_read(mut h, mut tmp) or {
			h.eof = true
			break
		}
		if rd <= 0 {
			h.eof = true
			break
		}
		h.rbuf << tmp[..rd]
	}
	take := if n < h.rbuf.len { n } else { h.rbuf.len }
	out := h.rbuf[..take].clone()
	h.rbuf = h.rbuf[take..].clone()
	return out
}

// net_h_read / net_h_write route I/O through the TLS layer when the handle is
// secure (dial-tls / tls-wrap), else the plain TCP conn — so the §3.4 stream
// verbs work identically over tls:// and tcp:// (one code path, two transports).
fn net_h_read(mut h NetHandle, mut buf []u8) !int {
	if h.ssl != unsafe { nil } {
		if net_read_deadline_on(h) && h.tls_read_deadline.unix() != 0 {
			return net_tls_bound_read(mut h, mut buf) or {
				net_tls_mark_failed(mut h, err)
				return err
			}
		}
		return h.ssl.read(mut buf) or {
			net_tls_mark_failed(mut h, err)
			return err
		}
	}
	if h.unix_conn != unsafe { nil } {
		return h.unix_conn.read(mut buf)!
	}
	if h.conn != unsafe { nil } {
		return h.conn.read(mut buf)!
	}
	return error('no connection')
}

fn C.mbedtls_ssl_get_bytes_avail(ssl voidptr) usize
fn C.mbedtls_ssl_check_pending(ssl voidptr) int

// net_tls_ssl_timeout is mbedTLS's own read-timeout code
// (MBEDTLS_ERR_SSL_TIMEOUT): an SSL read whose configured timeout lapsed
// returns it, with the context intact for a later read.
const net_tls_ssl_timeout = -0x6800

// net_tls_bound_read is ONE read on a TLS socket bounded by the absolute
// deadline net_arm_read_deadline armed (#1790; net.md §3.7 — the plain socket
// gets the same bound from its kernel deadline). Plaintext mbedTLS already
// holds (a decrypted record, or a whole record buffered but not yet
// processed) is read at once — socket-readable is not frame-available on a
// secured stream. Otherwise the wait for the socket to become readable is
// bounded by what is left of the deadline (a lapse is net.err_timed_out), and
// the record read after it is bounded by the same remainder through the SSL
// read timeout, then restored, so a read with no deadline keeps the
// connection's own default. A lapse leaves the TLS context intact: no byte is
// lost and the next read resumes the record.
fn net_tls_bound_read(mut h NetHandle, mut buf []u8) !int {
	pending := C.mbedtls_ssl_get_bytes_avail(&h.ssl.ssl) > 0
		|| C.mbedtls_ssl_check_pending(&h.ssl.ssl) != 0
	if !pending {
		mut remaining := h.tls_read_deadline - time.now()
		if remaining < time.millisecond {
			// mbedTLS's select counts whole milliseconds and reads 0 as no
			// timeout: a remainder under 1 ms (a lapsed one too) gets the
			// shortest bound, so bytes already in the socket are still read
			// as a plain TCP read takes them (recv before any wait) — before
			// this a sub-millisecond remainder answered a timeout without
			// looking at the socket, and an xsps:// poll (deadline=0, a 1 ms
			// first-byte budget) never read an event that had arrived (the
			// XAP2b reader's T2b, RULED: STREAM-1).
			remaining = time.millisecond
		}
		h.ssl.wait_for_read(remaining)!
	}
	mut left := h.tls_read_deadline - time.now()
	if left < time.millisecond {
		// mbedTLS reads a 0 ms timeout as none: a lapsed budget still gets
		// the shortest bound, never an unbounded record read.
		left = time.millisecond
	}
	prev := h.ssl.read_timeout()
	h.ssl.set_read_timeout(left)
	defer {
		h.ssl.set_read_timeout(prev)
	}
	return h.ssl.read(mut buf)!
}

// net_err_is_timeout reports whether a transport read error is a socket
// read-deadline lapse (V's net.err_timed_out, code errors_base+9, or a TLS
// read's MBEDTLS_ERR_SSL_TIMEOUT — #1790) rather than a clean EOF / reset.
// Used to distinguish CXER4507 from EOF in the read loops.
pub fn net_err_is_timeout(e IError) bool {
	if e.code() == net.err_timed_out_code || e.code() == net_tls_ssl_timeout {
		return true
	}
	return e.msg().contains('timed out')
}

// net_arm_read_deadline applies the handle's configured read deadline (#56) to
// the underlying conn as an ABSOLUTE deadline for the read operation about to
// run: `set_read_timeout(0)` makes V's wait_for_read honor the absolute
// `read_deadline`, which we set to now + read_deadline_ms. Called at the start
// of each read primitive so every operation gets a fresh budget. A no-op when
// no deadline is configured (the conn keeps its transport default). Covers TCP
// streams AND datagram sockets (net.md §3.7 marks set-deadline ✅ for udp; the
// udp half was a spec-compliance gap until the marine NMEA-ingest work needed
// it — a silent gateway must surface CXER4507, not block recv forever) AND TLS
// streams (#1790): mbedTLS owns that read path, so the absolute deadline is
// recorded on the handle and net_h_read bounds every TLS read by it
// (net_tls_bound_read) — an `xsps://` fabric receive honours its deadline as
// an `xsp://` one does.
//
// An absolute deadline on the handle (read_deadline_at, cx-core-code#97) is
// armed as itself — every read lapses at that one instant, a past one at once.
pub fn net_arm_read_deadline(mut h NetHandle) {
	if !net_read_deadline_on(h) {
		return
	}
	at := if h.read_deadline_at.unix() != 0 {
		h.read_deadline_at
	} else {
		time.now().add(h.read_deadline_ms * time.millisecond)
	}
	if h.ssl != unsafe { nil } {
		h.tls_read_deadline = at
		return
	}
	if h.conn != unsafe { nil } {
		h.conn.set_read_timeout(0)
		h.conn.set_read_deadline(at)
		return
	}
	if h.unix_conn != unsafe { nil } {
		return
	}
	if h.udp != unsafe { nil } {
		h.udp.set_read_timeout(0)
		h.udp.set_read_deadline(at)
	}
}

// net_read_deadline_on reports whether the handle carries a read deadline — a
// relative per-operation budget or an absolute instant (cx-core-code#97). Only
// then is a transport timeout a deadline lapse (CXER4507) rather than an EOF.
pub fn net_read_deadline_on(h &NetHandle) bool {
	return h.read_deadline_ms > 0 || h.read_deadline_at.unix() != 0
}

// net_read_deadline_text names the deadline a lapse exceeded, for the
// CXER4507 message: `200ms read deadline` or `read deadline (read-at <instant>)`.
pub fn net_read_deadline_text(h &NetHandle) string {
	if h.read_deadline_at.unix() != 0 {
		return 'read deadline (read-at ${h.read_deadline_at.format_rfc3339()})'
	}
	return '${h.read_deadline_ms}ms read deadline'
}

// NetReadKind classifies a single transport read (net_h_read_step).
pub enum NetReadKind {
	data    // n > 0 bytes read
	eof     // clean EOF / peer half-close (or a non-timeout read error)
	timeout // armed read deadline lapsed (only when the handle carries one)
}

// net_h_read_step performs one transport read into `tmp` and classifies the
// outcome. A read-deadline lapse is reported as `.timeout` ONLY when the handle
// carries a configured deadline (net_read_deadline_on) — otherwise every error
// (including the transport's own default timeout) maps to `.eof`, preserving
// the prior behavior for deadline-free reads and the http server's shared use
// of net_read_line_buf.
pub fn net_h_read_step(mut h NetHandle, mut tmp []u8) (NetReadKind, int) {
	n := net_h_read(mut h, mut tmp) or {
		if net_read_deadline_on(h) && net_err_is_timeout(err) {
			return NetReadKind.timeout, 0
		}
		// cx-core-code#333: a plain io.Eof is the clean end; a TLS io.Eof is
		// the TCP side closing with no close_notify (#332's rule); a timeout
		// with no configured deadline keeps its old reading; a unix stream's
		// end is V's error('none'). Anything else (a reset, a socket or
		// record error) marks the handle.
		clean := (err is io.Eof && h.ssl == unsafe { nil })
			|| (h.unix_conn != unsafe { nil } && err.msg() == 'none')
		if !clean && !net_err_is_timeout(err) {
			h.read_failed = true
		}
		return NetReadKind.eof, 0
	}
	if n <= 0 {
		return NetReadKind.eof, 0
	}
	return NetReadKind.data, n
}

pub fn net_h_write(mut h NetHandle, data []u8) !int {
	if h.ssl != unsafe { nil } {
		return h.ssl.write(data) or {
			net_tls_mark_failed(mut h, err)
			return err
		}
	}
	if h.unix_conn != unsafe { nil } {
		return h.unix_conn.write(data)!
	}
	if h.conn != unsafe { nil } {
		return h.conn.write(data)!
	}
	return error('no connection')
}

pub fn net_h_connected(h &NetHandle) bool {
	return h.ssl != unsafe { nil } || h.unix_conn != unsafe { nil } || h.conn != unsafe { nil }
}

// net_dial_tls_real performs a real TLS client handshake (mbedTLS) over a fresh
// TCP connection (§3.6). `opts.tls.verify` (default true) drives cert validation;
// an in-memory `ca` PEM is honored when provided; `alpn` is offered on the
// ClientHello (cx-platform-net#9) and `alpn-required` refuses a handshake the
// server answered with no protocol. SPKI pin, mTLS and DTLS are their own
// sub-layers.
// net_dial_tls_real connects TCP to the §4.5-PINNED IP, then TLS-wraps it with
// SNI/verification against the original hostname — so the pin holds (no mbedTLS
// re-resolve) AND the certificate is validated for the name, not the IP.
pub fn net_dial_tls_real(pinned string, host string, port int, opts cx.Node, a NetAddr) cx.Node {
	return net_dial_tls_real_any([pinned], host, port, opts, a)
}

// net_dial_tls_real_any is net_dial_tls_real over every §4.5-admitted
// candidate (net_ssrf_check_all), tried in order (net.md §4.4, #1776): the
// TCP dial falls back across them and the handshake then runs once, on the
// connection that opened, against the hostname.
pub fn net_dial_tls_real_any(cands []string, host string, port int, opts cx.Node, a NetAddr) cx.Node {
	topts := net_parse_tls_client_opts(opts)
	cfg := net_tls_connect_config(topts, '')
	label := if cands.len == 1 { net_join_host_port(cands[0], port) } else { net_join_host_port(host, port) }
	mut tcp, _ := net_dial_tcp_candidates(cands, port) or {
		return mk_err(net_dial_err_code(err), 'E_NET: connect ${label}: ${err.msg()}')
	}
	mut ssl := mbedtls.new_ssl_conn(cfg) or {
		tcp.close() or {}
		return mk_err(net_err_tls_handshake, 'E_NET_TLS_HANDSHAKE_FAILED: ssl init: ${err.msg()}')
	}
	ssl.connect(mut tcp, host) or {
		return mk_err(net_err_tls_handshake, 'E_NET_TLS_HANDSHAKE_FAILED: ${host}:${port}: ${err.msg()}')
	}
	proto := ssl.negotiated_alpn()
	if topts.alpn_required && topts.alpn.len > 0 && proto == '' {
		ssl.shutdown() or {}
		tcp.close() or {}
		return mk_err(net_err_tls_handshake, 'E_NET_TLS_HANDSHAKE_FAILED: ${host}:${port}: alpn-required and the server selected none of ${topts.alpn}')
	}
	mut h := &NetHandle{
		kind:      'socket'
		transport: 'tls'
		state:     'open'
		is_open:   true
		local:     net_own_end(tcp.addr() or { net.Addr{} }, 'tls')
		remote:    net_peer_end(tcp.peer_addr() or { net.Addr{} }, 'tls')
		secure:    true
		alpn:      proto
		ssl:       ssl
	}
	id := net_register(h)
	return net_socket_element(id, h)
}

// net_opts_tls_verify reads opts.tls.verify (default true per §3.6).
pub fn net_opts_tls_verify(opts cx.Node) bool {
	tls := net_opts_submap(opts, 'tls') or { return true }
	if v := net_map_get(tls, 'verify') {
		if v.is_scalar_node() {
			sv := v.scalar_value()
			if sv.is_bool() {
				return sv.bool_value()
			}
			if sv.is_string() {
				return sv.string_value() != 'false'
			}
		}
	}
	return true
}

pub fn net_opts_tls_str(opts cx.Node, key string) string {
	tls := net_opts_submap(opts, 'tls') or { return '' }
	if v := net_map_get(tls, key) {
		if v.is_scalar_node() {
			sv := v.scalar_value()
			if sv.is_string() {
				return sv.string_value()
			}
		}
	}
	return ''
}

// ── the ONE net `tls::map` → mbedTLS client config builder (net.md §3.6) ──
//
// RULED: 1396-a §2. `http.md` §3.1 promises the http client passes its
// `tls` map "verbatim to net"; before #1396 the client read only the
// top-level `verify`/`ca` and quietly dropped the map. The fix is not a
// second parser in the http client — it is THIS builder, which net's own
// `dial-tls` uses too, so the two surfaces cannot drift into meaning
// different things by the same key.

// NetTlsClientOpts is a parsed CLIENT-side `tls::map`. `ca`/`cert`/`key`
// are PEM CONTENT (net.md §3.6: "never a path"); `pins` are lowercase
// 64-hex SHA-256 digests of the peer's DER SubjectPublicKeyInfo.
pub struct NetTlsClientOpts {
pub mut:
	verify      bool = true
	ca          string
	cert        string
	key         string
	pins        []string
	min_version string
	server_name string
	// net.md §3.6 `alpn` ([sequence string], or one string) offered on the
	// ClientHello, in the caller's order; `alpn-required` refuses a server
	// that selects none (CXER4512). cx-platform-net#9.
	alpn          []string
	alpn_required bool
}

// net_parse_tls_client_opts reads the `tls` submap off an opts map.
pub fn net_parse_tls_client_opts(opts cx.Node) NetTlsClientOpts {
	mut o := NetTlsClientOpts{}
	o.verify = net_opts_tls_verify(opts)
	o.ca = net_opts_tls_str(opts, 'ca')
	o.cert = net_opts_tls_str(opts, 'cert')
	o.key = net_opts_tls_str(opts, 'key')
	o.min_version = net_opts_tls_str(opts, 'min-version')
	o.server_name = net_opts_tls_str(opts, 'server-name')
	o.pins = net_opts_tls_pins(opts)
	o.alpn = net_opts_tls_strs(opts, 'alpn')
	o.alpn_required = net_opts_tls_bool(opts, 'alpn-required', false)
	return o
}

// net_opts_tls_strs reads a `tls` key that is one string or a sequence of
// them, keeping order (ALPN is a preference list); blanks are dropped.
pub fn net_opts_tls_strs(opts cx.Node, key string) []string {
	mut out := []string{}
	tls := net_opts_submap(opts, 'tls') or { return out }
	v := net_map_get(tls, key) or { return out }
	mut items := []cx.Node{}
	if v.is_sequence_node() {
		items = v.sequence_node().items.clone()
	} else {
		items << v
	}
	for item in items {
		if item.is_scalar_node() {
			sv := item.scalar_value()
			if sv.is_string() {
				s := sv.string_value().trim_space()
				if s != '' {
					out << s
				}
			}
		}
	}
	return out
}

// net_opts_tls_bool reads a boolean `tls` key ('false'/'true' strings too).
pub fn net_opts_tls_bool(opts cx.Node, key string, dflt bool) bool {
	tls := net_opts_submap(opts, 'tls') or { return dflt }
	v := net_map_get(tls, key) or { return dflt }
	if v.is_scalar_node() {
		sv := v.scalar_value()
		if sv.is_bool() {
			return sv.bool_value()
		}
		if sv.is_string() {
			return sv.string_value() == 'true'
		}
	}
	return dflt
}

// net_opts_tls_has reports whether the `tls` submap carries a key at
// all — the difference between "not configured" (a shorthand or a
// default may fill it) and "configured to the default value".
pub fn net_opts_tls_has(opts cx.Node, key string) bool {
	tls := net_opts_submap(opts, 'tls') or { return false }
	if _ := net_map_get(tls, key) {
		return true
	}
	return false
}

// net_opts_tls_pins reads `tls.pin` as one hex digest or a sequence of
// them (§3.6 "sequence = any-match"). Case is normalised down.
pub fn net_opts_tls_pins(opts cx.Node) []string {
	mut out := []string{}
	tls := net_opts_submap(opts, 'tls') or { return out }
	v := net_map_get(tls, 'pin') or { return out }
	if v.is_scalar_node() {
		sv := v.scalar_value()
		if sv.is_string() {
			s := sv.string_value().trim_space().to_lower()
			if s != '' {
				out << s
			}
		}
		return out
	}
	if v.is_sequence_node() {
		v_seq := v.sequence_node()
		for item in v_seq.items {
			if item.is_scalar_node() {
				sv := item.scalar_value()
				if sv.is_string() {
					s := sv.string_value().trim_space().to_lower()
					if s != '' {
						out << s
					}
				}
			}
		}
	}
	return out
}

// net_tls_min_version maps net.md's `min-version` ("1.2"/"1.3") onto the
// mbedtls_ssl_protocol_version numbers. An unrecognised value is 0 —
// the mbedTLS default — rather than a refusal, matching the lenient
// parse the rest of the opts map takes.
pub fn net_tls_min_version(s string) u16 {
	return match s {
		'1.2', 'tls1.2', 'TLSv1.2' { u16(0x0303) }
		'1.3', 'tls1.3', 'TLSv1.3' { u16(0x0304) }
		else { u16(0) }
	}
}

// net_tls_connect_config turns parsed opts into the mbedTLS client config.
// `os_ca_path` is the platform trust-store FILE consulted only when the
// caller supplied no in-memory `ca` and verification is on; it is ignored
// when a client certificate is configured, because mbedTLS's
// `in_memory_verification` covers verify/cert/cert_key together — a
// caller that mixes the two must hand in the bundle's CONTENT as `ca`.
pub fn net_tls_connect_config(o NetTlsClientOpts, os_ca_path string) mbedtls.SSLConnectConfig {
	has_client_cert := o.cert != '' || o.key != ''
	mut ca := o.ca
	mut in_memory := ca != '' || has_client_cert
	if ca == '' && o.verify && os_ca_path != '' && !has_client_cert {
		ca = os_ca_path
		in_memory = false
	}
	return mbedtls.SSLConnectConfig{
		validate:               o.verify
		verify:                 ca
		cert:                   o.cert
		cert_key:               o.key
		in_memory_verification: in_memory
		min_tls_version:        net_tls_min_version(o.min_version)
		alpn_protocols:         o.alpn
	}
}

// ── SPKI pinning (net.md §3.6 `pin`, error CXER4513) ────────────────────
//
// mbedTLS holds the peer's parsed certificate and `pk_raw` is its DER
// SubjectPublicKeyInfo — what net.md pins, so a renewal that keeps the
// key keeps the pin valid. vlib declares `C.mbedtls_x509_crt` as an
// OPAQUE struct, so the field is unreachable from V without colliding
// with that declaration; cx_tls_spki.c is one C function instead, and
// the ssl context crosses as a void* so this file needs no mbedTLS
// struct of its own.


// net_tls_peer_spki_sha256 → the lowercase 64-hex SHA-256 of the peer's
// DER SubjectPublicKeyInfo, or '' when no peer certificate is available
// (no handshake yet, or an anonymous suite). The returned pointer is
// mbedTLS's own storage, so the digest is taken immediately and nothing
// is retained.
pub fn net_tls_peer_spki_sha256(mut c mbedtls.SSLConn) string {
	mut n := usize(0)
	p := C.cx_tls_peer_spki(voidptr(&c.ssl), &n)
	if isnil(p) || n == 0 {
		return ''
	}
	unsafe {
		return sha256.sum(p.vbytes(int(n))).hex()
	}
}

// net_tls_pin_ok reports whether the peer's SPKI matches ANY configured
// pin (§3.6 "sequence = any-match"). No pins configured = nothing to
// check.
pub fn net_tls_pin_ok(pins []string, got string) bool {
	if pins.len == 0 {
		return true
	}
	return got != '' && got in pins
}

// net_map_get returns the value node for a key in a `{k: v}` map literal (or
// the `[map …]` element spelling).
pub fn net_map_get(m cx.Node, key string) ?cx.Node {
	if m.is_map_node() {
		return m.map_get(key)
	}
	if m.is_element() && m.element_head().name == 'map' {
		m_el := m.element()
		for it in m_el.items {
			if it.is_element() && it.element_head().name == key && it.element().items.len > 0 {
				it_el := it.element()
				return it_el.items[0]
			}
		}
	}
	return none
}

fn net_opts_submap(opts cx.Node, key string) ?cx.Node {
	return net_map_get(opts, key)
}

// net_node_ms reads a deadline / timeout VALUE as MILLISECONDS. Accepts a
// `::duration` scalar (its canonical text, or i64 nanoseconds, → ms) or a bare numeric scalar
// (int/float, interpreted as ms — the form `{read-deadline: 2000}` in #56).
// Returns none for a non-numeric value.
pub fn net_node_ms(v cx.Node) ?i64 {
	if v.is_scalar_node() {
		sv := v.scalar_value()
		if v.scalar_kind() == cx.ScalarType.duration_type {
			if sv.is_int() {
				return sv.int_value() / 1_000_000 // ns → ms
			}
			// A duration scalar carries its canonical TEXT (`200ms`, `1m30s`):
			// read it, or `{read: 200ms}` answered none and the deadline was
			// dropped without a word (cx-core-code#74, cx-platform-net#7).
			if sv.is_string() {
				ns := duration_to_ns(sv.string_value()) or { return none }
				return ns / 1_000_000
			}
		}
		match sv.kind() {
			.int_kind { return sv.int_value() }
			.float_kind { return i64(sv.float_value()) }
			else {}
		}
	}
	return none
}

// net_map_get_ms reads a deadline / timeout option (by key) as milliseconds.
pub fn net_map_get_ms(m cx.Node, key string) ?i64 {
	v := net_map_get(m, key) or { return none }
	return net_node_ms(v)
}

pub fn net_socket_element(id int, h &NetHandle) cx.Node {
	mut attrs := [
		cx.Attribute{
			name:  'fd'
			value: cx.sv_of(i64(id))
		},
		cx.Attribute{
			name:  'transport'
			value: cx.sv_of(h.transport)
		},
		cx.Attribute{
			name:  'state'
			value: cx.sv_of(h.state)
		},
	]
	if h.secure {
		attrs << cx.Attribute{
			name:  'secure'
			value: cx.sv_of(true)
		}
	}
	if h.alpn != '' {
		attrs << cx.Attribute{
			name:  'alpn'
			value: cx.sv_of(h.alpn)
		}
	}
	attrs << cx.Attribute{
		name:  'on-close'
		value: cx.sv_of('net/close')
	}
	// cx-core-code#377: the §3 address snapshot travels on the value — local-addr /
	// remote-addr are allowed after close, and a closed handle keeps no record in the
	// process (net_handle_addr_snapshot reads it back). h.local / h.remote are set when the
	// handle is built and never reassigned.
	mut items := []cx.Node{}
	if h.local.len > 0 {
		items << cx.mk_element(cx.Element{
			name:  'local'
			items: h.local.map(net_addr_node(it))
		})
	}
	if r := h.remote {
		items << cx.mk_element(cx.Element{
			name:  'remote'
			items: [net_addr_node(r)]
		})
	}
	return cx.mk_element(cx.Element{
		name:  h.kind
		attrs: attrs
		items: items
	})
}

// net_addr_node is the §2.2 [addr] element of a (the one local-addr / remote-addr answer).
pub fn net_addr_node(a NetAddr) cx.Node {
	mut attrs := []cx.Attribute{}
	if a.family == 'unix' {
		attrs << cx.Attribute{
			name:  'path'
			value: cx.sv_of(a.path)
		}
		attrs << cx.Attribute{
			name:  'family'
			value: cx.sv_of('unix')
		}
	} else {
		attrs << cx.Attribute{
			name:  'host'
			value: cx.sv_of(a.host)
		}
		attrs << cx.Attribute{
			name:  'port'
			value: cx.sv_of(i64(a.port))
		}
		attrs << cx.Attribute{
			name:  'family'
			value: cx.sv_of(a.family)
		}
		if a.zone != '' {
			attrs << cx.Attribute{
				name:  'zone'
				value: cx.sv_of(a.zone)
			}
		}
	}
	return cx.mk_element(cx.Element{
		name:  'addr'
		attrs: attrs
	})
}

// net_handle_addr_snapshot answers the [addr] elements a [socket] / [listener] value carries
// under which ('local' / 'remote') — what local-addr / remote-addr answer for a closed
// handle (cx-core-code#377). Empty when the value carries none.
pub fn net_handle_addr_snapshot(n cx.Node, which string) []cx.Node {
	if !n.is_element() {
		return []cx.Node{}
	}
	for it in n.element().items {
		if it.is_element() && it.element().name == which {
			return it.element().items.filter(it.is_element())
		}
	}
	return []cx.Node{}
}

// net_strip_port removes a trailing :port from an "ip:port" / "[ip6]:port" form.
pub fn net_strip_port(s string) string {
	if s.starts_with('[') {
		if close := s.index(']') {
			return s[1..close]
		}
	}
	if li := s.last_index(':') {
		return s[..li]
	}
	return s
}

