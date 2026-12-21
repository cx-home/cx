@[has_globals]
module store

import cxnet

import code {
	xsp_decode_at,
	xsp_payload_value,
	bus_str,
	el_attr_str,
	arg_string,
	bytes_node,
	cap_guard,
	crypto_random_octets,
	crypto_string_node,
	is_err_value,
	mk_err,
	net_close_id,
	net_h_write,
	net_handle_id,
	net_mut_handle,
	render_canonical,
	x25519_clamp,
	x25519_scalar_base_mult,
	xsp_auth_child,
	xsp_auth_child_text,
	xsp_bin_frame_bytes,
}
import xsp {
	xsp_auth_stdlib_builtin,
}
import cx
import sync
import sync.stdatomic
import time
import strings
import encoding.hex
import crypto.sha256
import os

// store_xsp_client.v — the XSP STORE-PROFILE CLIENT (I5 stream 4 W6; spec
// spec/03-approved/xap/xsp_store_profile.md §8 migration order: "remote client via
// ObjWireTransport"). This is the THIRD ObjWireTransport impl beside the store wire and
// gRPC, plus the profile client arms for the catalog/admin verbs — together
// they make `cx-store://` (TLS) and `cx-store+xsp://` (cleartext, loopback/
// dev) full Layer-1 store URLs whose wire is the profile:
//
//  * ONE session per open handle: dial → mutual-or-anonymous XSP-AUTH
//    (M1–M4 through the SAME $xsp-auth:* calculus the daemon and the peer
//    worker use) → tenant-bound attach ([attach [tenant <store-name>]]) →
//    verbs as TEXT frames of canonical CX on fresh stream-ids. The session
//    persists across ops (reconnect-on-drop; an idle session past the probe
//    window is ping-probed before reuse so a liveness-swept connection is
//    re-established rather than surfacing as a spurious transport fault).
//  * Identity comes from open-opts (`xsp-did` + `xsp-seed-env` — the seed
//    ALWAYS rides an env var, never a URL or opts literal; the deprecated
//    bearer-in-URL pattern does not carry over). Absent = anonymous: the
//    daemon's floor policy decides (§6.1 posture).
//  * Error transparency (§4.1): an `error` frame's payload is the op-layer
//    [err …] value VERBATIM — CXER1121/1114/1110 and the PEP's [deny …]
//    cross unmapped. Only genuine transport faults synthesize CXER1101.
//  * The object wire (§7a): XspObjWireTransport adapts the store-HTTP-shaped
//    object-verb bodies RemoteObjectBackend speaks (bare-hex `h="…"`) to the
//    profile's varint-multihash envelopes (`h::bytes=0x…`, the crypto-agility
//    bijection) and back — so decompose-locally / transfer-only-missing /
//    advance-the-ref runs over the profile at exact parity with the other
//    two transports.

const xcl_max_frame = i64(16777216)
const xcl_reply_ticks = 30 // 1s idle ticks: unary-reply budget
const xcl_stream_ticks = 30 // per-frame budget while streaming
const xcl_probe_idle_ms = i64(2000) // reused-session ping-probe threshold
const xcl_keepalive_idle_ms = i64(400) // xcl_keepalive pings a session quiet this long
const xcl_beat_span_ms = i64(60000) // the heartbeat keeps a session this long past its last answer

// XspClientSession is the one live profile session behind an open
// cx-store(+xsp):// handle. Guarded by its own mutex — the store op lock
// already serializes ops per handle; the mutex makes the session safe under
// shared-handle concurrency too.
@[heap]
pub struct XspClientSession {
mut:
	mu       &sync.Mutex = unsafe { nil }
	tls      bool
	host     string
	port     int
	tenant   string // the store name — the M3 attach tenant
	endpoint string // the M1 channel-binding endpoint (the dial URL)
	did      string // client identity; '' = anonymous (floor)
	seed     []u8
	// the responder's DID, as its M2 proved it (set at each attach)
	peer_did string
	// live connection state
	connected   bool
	net_id      int
	handle      &code.NetHandle = unsafe { nil }
	next_stream i64 = 100
	last_used   i64
	// the feature tokens the daemon's transcript confirmed (set at each attach;
	// cx-platform-store#175 reads store-journal-append there)
	features string
	// the daemon's liveness window, read once at attach from its [session] answer
	// (xsp_store_profile.md §5.0 surface 2); 0 = not advertised
	liveness_ms i64
	// the heartbeat (cx-platform-store#139 S2b): running, and when it last wrote a ping
	beating   bool
	last_beat i64
	// cx-platform-store#192 trace: the session's last write of any frame, the heartbeat thread's
	// last pass (store_xsp_trace_192.v)
	last_wrote i64
	beat_pass  i64
	// cx-platform-store#175 lever (P): the streams of pipelined journal-append-all pages whose
	// answers are still on the wire, oldest first, and the errs answered for them not yet handed
	// back (store_xsp_journal_pipeline.v)
	pipe      []i64
	pipe_errs []cx.Node
	// set by a pipelined run's first page, answered alone and landed: the next pages go pipelined
	pipe_open bool
	// cx-platform-fabric#29 S1: the heartbeat's span on this session; 0 = xcl_beat_span_ms (a test
	// shortens it)
	beat_span_ms i64
}

// xcl_beat_span_of — how long past its last answer the heartbeat keeps this session
fn xcl_beat_span_of(s &XspClientSession) i64 {
	return if s.beat_span_ms > 0 { s.beat_span_ms } else { xcl_beat_span_ms }
}

// xcl_probe_after_ms — a reused session idle longer than this is ping-probed first: the
// fixed threshold, or half the daemon's liveness window when that is shorter
// (cx-platform-store#139: a 300 ms window swept a session the client reused unprobed at
// 300–2,000 ms idle, and its put answered CXER1101)
fn xcl_probe_after_ms(s &XspClientSession, fixed i64) i64 {
	if s.liveness_ms > 0 && s.liveness_ms / 2 < fixed {
		return s.liveness_ms / 2
	}
	return fixed
}

// xcl_liveness_of reads `liveness-ms=N` out of the daemon's [store-session …] answer; 0 when
// absent
fn xcl_liveness_of(txt string) i64 {
	i := txt.index('liveness-ms=') or { return 0 }
	mut j := i + 'liveness-ms='.len
	mut v := i64(0)
	for j < txt.len && txt[j] >= `0` && txt[j] <= `9` {
		v = v * 10 + i64(txt[j] - `0`)
		j++
	}
	return v
}

// xcl_session returns the session hanging off a RemoteBackend, mutable (the
// backend rides behind `&` everywhere; the session is @[heap] with its own
// lock — the ow_note_fail pattern).
fn xcl_session(rb &RemoteBackend) ?&XspClientSession {
	if rb.xsp == unsafe { nil } {
		return none
	}
	return unsafe { rb.xsp }
}

fn xcl_unreachable(op string, detail string) cx.Node {
	tail := if detail != '' { ': ${detail}' } else { '' }
	return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: xsp ${op}${tail}')
}

// ── session lifecycle ────────────────────────────────────────────────────────

fn xcl_teardown_locked(mut s XspClientSession) {
	// a pipelined page whose answer never came is a page the run cannot count as landed
	xcl_pipe_lost_locked(mut s)
	if s.connected {
		net_close_id(s.net_id)
	}
	s.connected = false
	s.handle = unsafe { nil }
}

// xcl_hangup — cx-platform-store#152: the handle that held this session is
// closed, so its connection goes now; a later exchange on the session redials.
// A closed replicated journal kept its sessions to the voters open for the
// life of the process (2 descriptors per open / close).
fn xcl_hangup(rb &RemoteBackend) {
	if rb == unsafe { nil } {
		return
	}
	sref := xcl_session(rb) or { return }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	xcl_teardown_locked(mut s)
	s.mu.unlock()
}

// xsp_tls_ca_env — cx-private#2036 S7 piece 7: the CA (its PEM, or a path to
// it) every xsps:// / cx-store:// dial of this process verifies the peer
// against. The Helm chart's nodes and operator serve and dial with a
// certificate the chart's own CA signs, which no system root knows. Unset: the
// system roots (net.md §3.6).
pub const xsp_tls_ca_env = 'CX_STORE_TLS_CA'

// xcl_dial_opts — the dial's opts: the handshake read deadline and, for a TLS
// dial under CX_STORE_TLS_CA, tls.ca (PEM content, verified in memory); an
// unreadable CX_STORE_TLS_CA is refused by name, never dialled with the
// system roots in its place
fn xcl_dial_opts(s &XspClientSession) !cx.Node {
	mut items := [cx.mk_entry('read-deadline', cx.mk_int(i64(xsp_handshake_budget_ms)))]
	trust := os.getenv(xsp_tls_ca_env)
	if s.tls && trust != '' {
		pem := svc_load_pem(trust) or { return error('${xsp_tls_ca_env}: ${err.msg()}') }
		items << cx.mk_entry('tls', cx.mk_map([cx.mk_entry('ca', cx.mk_string(pem))]))
	}
	return cx.mk_map(items)
}

// xcl_connect_locked dials and attaches: XSP-AUTH M1–M4 through the shipped
// calculus, tenant-bound, anonymous unless the session carries an identity.
// Returns an [err] node on failure (CXER1101 transport; handshake refusals
// verbatim).
fn xcl_connect_locked(mut s XspClientSession) ?cx.Node {
	url := if s.tls { 'tls://${s.host}:${s.port}' } else { 'tcp://${s.host}:${s.port}' }
	opts := xcl_dial_opts(s) or { return xcl_unreachable('dial ${url}', err.msg()) }
	conn := cxnet.net_dial_impl(if s.tls { 'net-dial-tls' } else { 'net-dial-tcp' }, [
		cx.mk_string(url),
		opts,
	])
	if is_err_value(conn) {
		mut detail := ''
		if conn.is_element() {
			detail = el_attr_str(conn.element(), 'code')
			m := el_attr_str(conn.element(), 'message')
			if m != '' {
				detail += ': ${m}'
			}
		}
		return xcl_unreachable('dial ${url}', detail)
	}
	net_id := net_handle_id(conn) or { return xcl_unreachable('dial ${url}', 'no handle') }
	mut h := net_mut_handle(conn) or { return xcl_unreachable('dial ${url}', 'no handle') }
	h.read_deadline_ms = xsp_handshake_budget_ms // until M4 (RULED: 1317-h)

	// M1 (hello) — anonymous unless the open-opts named an identity.
	nonce := crypto_random_octets(32) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'entropy unavailable')
	}
	eph_priv := crypto_random_octets(32) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'entropy unavailable')
	}
	mut sk := eph_priv.clone()
	x25519_clamp(mut sk)
	eph_pub := x25519_scalar_base_mult(sk)
	mut m1_items := [
		sw_kv('nonce', bytes_node(nonce)),
		sw_kv('eph', bytes_node(eph_pub)),
		sw_kv('endpoint', crypto_string_node(s.endpoint)),
		sw_kv('offer-profiles', crypto_string_node('store')),
		// S6 §4.3: the embedded client offers store-journal — the journal
		// pushdown family rides its sessions; §4.4: store-compute, the
		// document pushdown family (canonical sorted set); cx-platform-store#175:
		// store-journal-append, an append-all's page as one request; store-journal-served, the
		// journal's reads and appends run by the daemon (step 2).
		sw_kv('offer-features', crypto_string_node('credit store-compute store-delta store-feed store-journal store-journal-append store-journal-served')),
	]
	if s.did != '' {
		m1_items << sw_kv('did', crypto_string_node(s.did))
	}
	m1 := xsp_auth_stdlib_builtin('xsp-auth-hello', [cx.mk_map(m1_items)]) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'hello failed')
	}
	if is_err_value(m1) {
		net_close_id(net_id)
		return m1
	}
	m2 := xcl_handshake_turn(mut h, m1) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'no M2')
	}
	if is_err_value(m2) {
		net_close_id(net_id)
		return m2 // the responder's refusal, verbatim
	}
	// M3 (prove) — tenant-bound attach; key only when mutual.
	mut attach_items := []cx.Node{}
	if s.tenant != '' {
		attach_items << cx.mk_element(cx.Element{
			name:  'tenant'
			items: [bus_str(s.tenant)]
		})
	}
	mut m3_items := [
		sw_kv('eph-priv', bytes_node(eph_priv)),
		sw_kv('attach', cx.mk_element(cx.Element{
			name:  'attach'
			items: attach_items
		})),
	]
	if s.did != '' {
		m3_items << sw_kv('key', bytes_node(s.seed))
	}
	m3 := xsp_auth_stdlib_builtin('xsp-auth-prove', [m1, m2, cx.mk_map(m3_items)]) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'prove failed')
	}
	if is_err_value(m3) {
		net_close_id(net_id)
		return m3
	}
	m4 := xcl_handshake_turn(mut h, m3) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'no M4')
	}
	if is_err_value(m4) {
		net_close_id(net_id)
		return m4 // attach refusal (mount unknown, no common profile, …) verbatim
	}
	done := xsp_auth_stdlib_builtin('xsp-auth-finish', [m1, m2, m4,
		cx.mk_map([sw_kv('eph-priv', bytes_node(eph_priv))])]) or {
		net_close_id(net_id)
		return xcl_unreachable('attach', 'finish failed')
	}
	if is_err_value(done) {
		net_close_id(net_id)
		return done // transcript-confirm failure (downgrade strip, …) verbatim
	}
	mut confirmed := ''
	if done.is_element() {
		if conf := xsp_auth_child(done.element(), 'confirmed') {
			confirmed = el_attr_str(conf, 'profiles')
			s.features = el_attr_str(conf, 'features')
			if s.features.split(' ').contains(sxj_served_feature) {
				stdatomic.add_u64(&g_xcl_served_sessions, 1)
			}
		}
	}
	if !confirmed.split(' ').contains('store') {
		net_close_id(net_id)
		return mk_err('cx-err:CXER1101', 'E_STORE_BACKEND_UNREACHABLE: xsp attach: the responder did not confirm the store profile (confirmed "${confirmed}")')
	}
	// M4 is exchanged and transcript-confirmed, so the handshake budget's
	// scope has ended: revert to the idle tick (RULED: 1317-h — the budget
	// runs "from accept/dial until M4 is exchanged", on both sides). The
	// responder had a revert site already; the client had none, so this one
	// is added rather than found, and it is what keeps every POST-attach
	// read on exactly the deadline it has today.
	h.read_deadline_ms = xsp_idle_tick_ms
	if m2.is_element() {
		s.peer_did = xsp_auth_child_text(m2.element(), 'responder') or { '' }
	}
	s.connected = true
	s.net_id = net_id
	s.handle = h
	s.last_used = time.now().unix_milli()
	return xcl_after_attach_locked(mut s)
}

// xcl_after_attach_locked reads the session's limits once and starts its heartbeat. A read that
// tore the session down (the daemon closed it before answering) is the attach's failure: the
// caller writes its request on s.handle next, and a torn-down session has none
// (cx-platform-store#139 S2c: connect answered none and the caller's net_h_write dereferenced a
// nil handle).
fn xcl_after_attach_locked(mut s XspClientSession) ?cx.Node {
	if s.liveness_ms == 0 {
		xcl_read_session_limits_locked(mut s)
		if !s.connected {
			return xcl_unreachable('attach', 'closed reading the session limits')
		}
	}
	if s.connected && s.liveness_ms > 0 && !s.beating {
		s.beating = true
		stdatomic.add_u64(&xcl_beats.live, 1)
		spawn xcl_heartbeat(mut s)
	}
	return none
}

// XclBeats counts the heartbeat threads running in this process (cx-platform-store#139 S2c: a
// dropped handle's thread ends within xcl_beat_span_ms + the window)
struct XclBeats {
mut:
	live u64
}

const xcl_beats = &XclBeats{}

fn xcl_beats_live() u64 {
	return stdatomic.load_u64(&xcl_beats.live)
}

fn xcl_beat_end(mut s XspClientSession) {
	s.beating = false
	stdatomic.sub_u64(&xcl_beats.live, 1)
}

// xcl_heartbeat keeps a session inside the daemon's liveness window while its handle computes off
// the wire (cx-platform-store#139 S2b): every window/3 it writes a ping on a session quiet that
// long, not waiting for the pong (the window counts a frame's arrival, and the pong is answered
// under the daemon's lock; an exchange skips a stray pong by its stream). A redial instead costs a
// handshake whose turns wait on that lock behind other clients' writes ('xsp attach: no M4' under
// load). It ends when the session drops, a ping cannot be written (the next ensure redials), or
// the session has had no answer for xcl_beat_span_ms; then it tears the session down first
// (cx-platform-fabric#29 S1), unless a pipelined page is still owed an answer.
fn xcl_heartbeat(mut s XspClientSession) {
	mut slept_from := i64(0)
	mut nap := i64(0)
	for {
		l0 := sx_now_ms()
		if slept_from > 0 && l0 - slept_from > nap + 50 {
			sx_t192('heartbeat thread ${s.host}:${s.port}: a sleep of ${nap} ms took ${l0 - slept_from} ms')
		}
		s.mu.lock()
		if sx_now_ms() - l0 > 50 {
			sx_t192('heartbeat thread ${s.host}:${s.port}: waited ${sx_now_ms() - l0} ms for the session lock')
		}
		s.beat_pass = sx_now_ms()
		w := s.liveness_ms
		now := time.now().unix_milli()
		idled := now - s.last_used > xcl_beat_span_of(s)
		if w <= 0 || !s.connected || idled {
			// cx-platform-fabric#29 S1: a session left connected past the span is one the daemon
			// hangs up a window later (it hears no more pings), and its descriptor then sat in
			// CLOSE_WAIT, then CLOSED, until the session's next use. So it closes here; the next
			// use dials again (xcl_ensure_locked). A session with a pipelined page still unanswered
			// is left connected: that page's answer is read by its run.
			if idled && s.connected && s.pipe.len == 0 {
				xcl_teardown_locked(mut s)
			}
			xcl_beat_end(mut s)
			s.mu.unlock()
			return
		}
		third := if w / 3 > 20 { w / 3 } else { i64(20) }
		if now - s.last_used >= third && now - s.last_beat >= third {
			s.next_stream++
			if b := sx_frame_text('ping', s.next_stream, 'beat', false) {
				net_h_write(mut s.handle, b) or {
					xcl_teardown_locked(mut s)
					xcl_beat_end(mut s)
					s.mu.unlock()
					return
				}
				s.last_beat = now
				xcl_wrote(mut s, 'the heartbeat thread')
			}
		}
		s.mu.unlock()
		slept_from = sx_now_ms()
		nap = third
		time.sleep(third * time.millisecond)
	}
}

// xcl_beat_third_ms — the heartbeat's cadence on a session whose daemon stated a window: a third of
// it, at least 20 ms (inside xsp.md §5.1's half-window SHOULD)
fn xcl_beat_third_ms(s &XspClientSession) i64 {
	return if s.liveness_ms / 3 > 20 { s.liveness_ms / 3 } else { i64(20) }
}

// xcl_wait_beat_locked — the beat of a receive loop that holds s.mu (cx-platform-store#192): an
// exchange or a stream holds the session's lock from its request to its answer, so xcl_heartbeat
// cannot write meanwhile, and a daemon holding the answer past the window heard nothing from the
// peer (xsp.md §5.1: liveness is judged on inbound frames only; 'the reference client heartbeats
// from its receive drain loop'). Once the session has been write-idle (since `wrote`) for a third
// of the window it writes a ping, not waiting for the pong (the loop skips a stray pong by its
// stream), and answers the moment of its last write. A write that fails is left to the loop's next
// read, which sees the connection closed. A session with no window (liveness_ms <= 0) never beats.
fn xcl_wait_beat_locked(mut s XspClientSession, wrote i64) i64 {
	if s.liveness_ms <= 0 {
		return wrote
	}
	now := sx_now_ms()
	if now - wrote < xcl_beat_third_ms(s) {
		return wrote
	}
	s.next_stream++
	b := sx_frame_text('ping', s.next_stream, 'beat', false) or { return now }
	net_h_write(mut s.handle, b) or { return now }
	s.last_beat = now
	xcl_wrote(mut s, "a receive loop's beat")
	return now
}

// xcl_idle_ms — the idle time of a receive loop's wait that began at `w0`: at least 1 ms, and at most
// one 1 s idle tick — no wait is longer, so a longer one is the process suspended (a SIGSTOP, a
// sleeping machine), which the tick count it replaces read as one tick, not as the budget spent
fn xcl_idle_ms(w0 i64) i64 {
	d := sx_now_ms() - w0
	if d < 1 {
		return 1
	}
	return if d > xsp_idle_tick_ms { i64(xsp_idle_tick_ms) } else { d }
}

// XclWait — what xcl_wait_frame_locked saw: the next frame whole in the buffer, no byte of it in
// the wait, or bytes of it in and more to come
enum XclWait {
	whole
	idle
	partial
}

// xcl_wait_frame_locked waits on a beating session's socket until the next frame is WHOLE in the
// session's buffer, for at most half a beat at a time (never past the 1 s idle tick), so the loop
// that called it beats again before a third of the window has passed (cx-platform-store#192).
// The frame read (xsp_read_frame) waits in 1 s ticks for the rest of a frame whose first bytes are
// in, and writes nothing meanwhile: box-p-rs192dn (9241285e) r10/r18, a client stood 262-393 ms in
// the read of one event of a query stream, the daemon heard nothing for its 300 ms window and
// closed the session. So the wait for the whole frame is here, in short steps:
//   .whole   — the frame read that follows answers from the buffer (or the connection closed, or
//              the head is one the frame read refuses: it sees that at once);
//   .idle    — no byte came in this wait (the caller counts the time against its budget);
//   .partial — bytes came and the frame is not whole yet (progress: nothing is counted).
// A session with no window reads as before (.whole: the frame read does all the waiting).
fn xcl_wait_frame_locked(mut s XspClientSession) XclWait {
	if s.liveness_ms <= 0 || s.handle == unsafe { nil } {
		return .whole
	}
	if xsp_frame_buffered(s.handle, xcl_max_frame) {
		return .whole
	}
	mut half := xcl_beat_third_ms(s) / 2
	if half > xsp_idle_tick_ms {
		half = i64(xsp_idle_tick_ms)
	}
	had := s.handle.rbuf.len
	s.handle.read_deadline_ms = half
	t0 := sx_now_ms()
	mut st := XclWait.idle
	for {
		kind := xsp_read_more(mut s.handle, xsp_frame_span(s.handle, xcl_max_frame) - s.handle.rbuf.len)
		if kind == .eof {
			st = .whole // the frame read sees the close
			break
		}
		if kind == .timeout {
			st = if s.handle.rbuf.len > had { XclWait.partial } else { XclWait.idle }
			break
		}
		if xsp_frame_buffered(s.handle, xcl_max_frame) {
			st = .whole
			break
		}
		if sx_now_ms() - t0 >= half {
			st = .partial
			break
		}
	}
	s.handle.read_deadline_ms = xsp_idle_tick_ms
	return st
}

// xcl_read_session_limits_locked asks the daemon its session limits once per session
// (`[session]`, §5.0 surface 2) and keeps its liveness window: one raw turn at attach, not
// counted in xcl_exchanges. A daemon that answers nothing usable leaves 0 (the fixed probe
// thresholds); a connection that closes on it is torn down for the next ensure to redial.
// The reply is waited for as any unary reply is (xcl_reply_ticks): the daemon answers it under
// its lock, so behind another client's long turn it comes late, and a 2-tick read left 0 — no
// heartbeat, the 2,000 ms probe gap back exactly under load — while the late reply was then
// skipped by stream (cx-platform-store#139 S2c).
fn xcl_read_session_limits_locked(mut s XspClientSession) {
	s.next_stream++
	stream := s.next_stream
	b := sx_frame_text('request', stream, '[session]', false) or { return }
	net_h_write(mut s.handle, b) or {
		xcl_teardown_locked(mut s)
		return
	}
	mut ticks := 0
	for ticks < xcl_reply_ticks {
		st, raw := xsp_read_frame(mut s.handle, xcl_max_frame)
		match st {
			.idle {
				ticks++
				continue
			}
			.closed {
				xcl_teardown_locked(mut s)
				return
			}
			.frame {
				node := xsp_decode_at(raw, 0)
				if !node.is_element() || node.element().name != 'frame' {
					return
				}
				fe := node.element()
				if el_attr_str(fe, 'stream') != '${stream}' {
					continue // a stream-0 advert
				}
				t := el_attr_str(fe, 'type')
				if t == 'reply' {
					pv := xsp_payload_value(fe) or { return }
					txt := arg_string(pv) or { return }
					s.liveness_ms = xcl_liveness_of(txt)
					s.last_used = time.now().unix_milli()
					return
				}
				if t == 'error' {
					s.liveness_ms = -1 // asked once: no limits to read
					return
				}
				continue
			}
		}
	}
}

// xcl_handshake_turn sends one handshake message as a BINARY stream-0 request
// and returns the reply/error payload (the peer worker's turn, client-side).
fn xcl_handshake_turn(mut h code.NetHandle, msg cx.Node) ?cx.Node {
	b := xsp_bin_frame_bytes('request', 0, msg) or { return none }
	net_h_write(mut h, b) or { return none }
	mut ticks := 0
	for ticks < xsp_handshake_turn_reads {
		st, raw := xsp_read_frame(mut h, xcl_max_frame)
		match st {
			.idle {
				ticks++
				continue
			}
			.closed {
				return none
			}
			.frame {
				node := xsp_decode_at(raw, 0)
				if !node.is_element() {
					return none
				}
				fe := node.element()
				if fe.name != 'frame' {
					return none
				}
				return xsp_payload_value(fe)
			}
		}
	}
	return none
}

// xcl_ensure_locked makes the session usable: fresh connect, or a ping probe
// on an idle reused session (the liveness sweeper may have closed it —
// re-establish rather than surface a spurious CXER1101).
fn xcl_ensure_locked(mut s XspClientSession) ?cx.Node {
	// every other exchange on the session reads the pipelined pages' answers first, so no
	// answer is read as unrelated traffic and the wire order stays the run's
	xcl_pipe_collect_locked(mut s, 0)
	if s.connected {
		if time.now().unix_milli() - s.last_used <= xcl_probe_after_ms(s, xcl_probe_idle_ms) {
			return none
		}
		// a probe the daemon does not answer in time is a busy daemon (its pong waits on its lock),
		// not a closed session: that one reads .closed (cx-platform-store#139 S2b)
		if xcl_probe_locked(mut s) != .closed {
			return none
		}
		xcl_teardown_locked(mut s)
	}
	return xcl_connect_locked(mut s)
}

// xcl_keepalive connects `rb`'s session when it is down and probes it when
// it has idled past xcl_probe_idle_ms — a link that must be ready the moment
// it carries something (store_group_serve.v grp_link_keepalive)
fn xcl_keepalive(rb &RemoteBackend) bool {
	sref := xcl_session(rb) or { return false }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	k0 := time.now()
	if s.connected {
		if k0.unix_milli() - s.last_used <= xcl_probe_after_ms(s, xcl_keepalive_idle_ms) {
			return true
		}
		if xcl_ping_locked(mut s) {
			s.last_used = time.now().unix_milli()
			return true
		}
		xcl_teardown_locked(mut s)
	}
	if _ := xcl_connect_locked(mut s) {
		return false
	}
	return true
}

enum XclProbe {
	alive
	closed
	silent
}

// xcl_ping_locked runs one ping→pong round trip on the live session.
fn xcl_ping_locked(mut s XspClientSession) bool {
	return xcl_probe_locked(mut s) == .alive
}

// xcl_probe_locked is one ping on the live session: .alive on its pong (matched by stream — a
// heartbeat's pong is not this answer), .closed when the write fails, the connection closes or a
// frame does not decode, .silent when no pong came in 5 idle ticks
fn xcl_probe_locked(mut s XspClientSession) XclProbe {
	s.next_stream++
	stream := s.next_stream
	b := sx_frame_text('ping', stream, 'probe', false) or { return .closed }
	net_h_write(mut s.handle, b) or { return .closed }
	// cx-platform-store#192: the loop beats while it waits (xcl_wait_beat_locked); its budget is
	// the idle time, in ms, of the 1 s ticks it counted
	mut idle := i64(0)
	mut wrote := sx_now_ms()
	for idle < i64(5) * xsp_idle_tick_ms {
		wrote = xcl_wait_beat_locked(mut s, wrote)
		w0 := sx_now_ms()
		match xcl_wait_frame_locked(mut s) {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.partial {
				continue
			}
			.whole {}
		}
		st, raw := xsp_read_frame(mut s.handle, xcl_max_frame)
		match st {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.closed {
				return .closed
			}
			.frame {
				node := xsp_decode_at(raw, 0)
				if node.is_element() && node.element().name == 'frame' {
					fe := node.element()
					if el_attr_str(fe, 'type') == 'pong' && el_attr_str(fe, 'stream') == '${stream}' {
						return .alive
					}
					// anything else (a heartbeat's pong, a late advert) — keep reading
					continue
				}
				return .closed
			}
		}
	}
	return .silent
}

// xcl_frame_payload_node extracts a frame's payload as a parsed node: text
// frames carry canonical CX (parse it); binary frames (handshake-era errors)
// carry the value directly.
// xcl_reply_text_parses counts the reply payload texts the client reads through the text parser
// (cx-platform-store#59: store_xsp_reply_read_test.v)
__global (
	xcl_reply_text_parses u64
	// xcl_exchanges counts the request/answer exchanges this client makes on the store wire
	// (cx-platform-store#59/#60: a put-doc is one docs-put; store_xsp_put_doc_one_exchange_test.v)
	xcl_exchanges u64
)

fn xcl_frame_payload_node(fe cx.Element) ?cx.Node {
	pv := xsp_payload_value(fe) or { return none }
	return xcl_payload_value_node(pv, el_attr_str(fe, 'binary') == 'true')
}

// xcl_payload_value_node reads a frame's payload value `pv`: a binary payload is the value; a
// text payload is read as the reply text it carries (xcl_frame_payload_node's reading)
fn xcl_payload_value_node(pv cx.Node, binary bool) ?cx.Node {
	if binary {
		return pv
	}
	txt := arg_string(pv) or { return none }
	if r := xcl_docs_put_result_read(txt) {
		return r
	}
	if r := xcl_doc_reply_read(txt) {
		return r
	}
	if store_counting {
		xcl_reply_text_parses++
	}
	doc := cx.parse(txt) or { return none }
	if doc.elements.len == 0 {
		return none
	}
	return doc.elements[0]
}

// xcl_docs_put_result_read reads a docs-put reply in exactly the shape the daemon writes
// (sx_docs_put_reply: `[docs-put-result` then ` [d hash="H"]` per document, then `]`, H a
// non-empty run of letters, digits and `:-_.+/=`) into the node the text parser makes of it,
// with no parser (cx-platform-store#59: the parser's allocations on every single write were the
// largest store-side share of the client's garbage, whose collections are write-1's p99). Any
// other text answers none and is parsed as before.
fn xcl_docs_put_result_read(txt string) ?cx.Node {
	head := '[docs-put-result'
	pre := ' [d hash="'
	if txt.len < head.len + 1 || !txt.starts_with(head) {
		return none
	}
	mut items := []cx.Node{}
	mut i := head.len
	for {
		if i >= txt.len {
			return none
		}
		if txt[i] == `]` {
			if i + 1 != txt.len {
				return none
			}
			break
		}
		if i + pre.len > txt.len {
			return none
		}
		for k in 0 .. pre.len {
			if txt[i + k] != pre[k] {
				return none
			}
		}
		j := i + pre.len
		mut k := j
		for k < txt.len && xcl_hash_byte(txt[k]) {
			k++
		}
		if k == j || k + 2 > txt.len || txt[k] != `"` || txt[k + 1] != `]` {
			return none
		}
		items << cx.mk_element(cx.Element{
			name:  'd'
			attrs: [
				cx.Attribute{
					name:  'hash'
					value: cx.sv_string(txt[j..k])
				},
			]
		})
		i = k + 2
	}
	return cx.mk_element(cx.Element{
		name:  'docs-put-result'
		items: items
	})
}

// xcl_doc_reply_read reads a present `get` reply in exactly the shape the daemon writes (store_xsp_serve.v,
// the `get` arm: `[doc hash="H" present=true [body::bytes 0xX]]`, H a non-empty run of letters, digits
// and `:-_.+/=`, X a non-empty even run of lowercase hex digits, as `[]u8.hex()` spells it) into the
// node the text parser makes of it, with no parser (cx-platform-store#61: each read's reply, a token
// the length of the document's ast_bin in hex, went through the full parser; the read row's p99 is the
// client's collections). Any other text answers none and is parsed as before.
fn xcl_doc_reply_read(txt string) ?cx.Node {
	head := '[doc hash="'
	mid := '" present=true [body::bytes 0x'
	if txt.len < head.len + mid.len + 4 || !txt.starts_with(head) || !txt.ends_with(']]') {
		return none
	}
	mut k := head.len
	for k < txt.len && xcl_hash_byte(txt[k]) {
		k++
	}
	if k == head.len || k + mid.len > txt.len {
		return none
	}
	for m in 0 .. mid.len {
		if txt[k + m] != mid[m] {
			return none
		}
	}
	hs := k + mid.len
	he := txt.len - 2
	if he <= hs || (he - hs) % 2 != 0 {
		return none
	}
	for m in hs .. he {
		c := txt[m]
		if !((c >= `0` && c <= `9`) || (c >= `a` && c <= `f`)) {
			return none
		}
	}
	body := cx.mk_element(cx.Element{
		name:  'body'
		items: [cx.mk_scalar(.bytes_type, cx.sv_string(txt[hs - 2..he]))]
		meta:  &cx.ElementMeta{
			data_type: 'bytes'
		}
	})
	return cx.mk_element(cx.Element{
		name:  'doc'
		attrs: [
			cx.Attribute{
				name:  'hash'
				value: cx.sv_string(txt[head.len..k])
			},
			cx.Attribute{
				name:      'present'
				value:     cx.sv_bool(true)
				has_dtype: true
				dtype:     .bool_type
			},
		]
		items: [body]
	})
}

fn xcl_hash_byte(c u8) bool {
	return (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || (c >= `0` && c <= `9`)
		|| c == `:` || c == `-` || c == `_` || c == `.` || c == `+` || c == `/`
		|| c == `=`
}

// ── one request → one reply ─────────────────────────────────────────────────

// xcl_exchange sends one verb (canonical CX text) and returns the reply/error
// payload node. ok=false ONLY on a transport fault (errn = CXER1101); a
// server-side [err]/[deny] is a COMPLETED exchange (ok=true, node = the value
// verbatim — error transparency, §4.1).
fn xcl_exchange(rb &RemoteBackend, op string, verb string) (cx.Node, bool) {
	return xcl_exchange_ticks(rb, op, verb, xcl_reply_ticks)
}

// xcl_exchange_ticks is xcl_exchange waiting at most `ticks` 1 s idle ticks for the
// answer (a group append's try, cx-private#2060: never the whole group deadline)
fn xcl_exchange_ticks(rb &RemoteBackend, op string, verb string, ticks int) (cx.Node, bool) {
	pv, binary, ftype, errn, ok := xcl_exchange_payload_ticks(rb, op, verb, ticks)
	if !ok {
		return errn, false
	}
	payload := xcl_payload_value_node(pv, binary) or {
		return xcl_unreachable(op, 'unreadable ${ftype} payload'), false
	}
	return payload, true
}

// xcl_frame_type_names: the reply-side names of XSP/1's frame type bytes 1..8 (xsp.md §2)
const xcl_frame_type_names = ['', 'request', 'event', 'reply', 'cancel', 'ping', 'pong', 'error', 'credit']

// xcl_exchange_payload_ticks is xcl_exchange_frame_ticks reading each frame off the wire as its
// head and its payload (xsp_read_frame_parts) and the frame's fields from the head's bytes
// (cx-platform-store#61: a point read's reply was copied whole, decoded into a [frame …] element of
// seven string attributes with its payload copied again, to read its type, stream and binary
// flag). The same frames are refused (version, an unknown type, a reserved flag bit, a payload
// that does not decode: broken framing, the connection torn down) and answered: the payload value
// of the request's stream's reply or error frame, (value, binary, type, err, ok).
fn xcl_exchange_payload_ticks(rb &RemoteBackend, op string, verb string, budget int) (cx.Node, bool, string, cx.Node, bool) {
	if d := cap_guard('net', 'store xsp ${op}') {
		return cx.mk_null(), false, '', d, false
	}
	if store_counting {
		xcl_exchanges++
	}
	sref := xcl_session(rb) or {
		return cx.mk_null(), false, '', xcl_unreachable(op, 'no session'), false
	}
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if errn := xcl_ensure_locked(mut s) {
		return cx.mk_null(), false, '', errn, false
	}
	s.next_stream++
	stream := s.next_stream
	b := sx_frame_text('request', stream, verb, false) or {
		return cx.mk_null(), false, '', xcl_unreachable(op, 'frame encode'), false
	}
	net_h_write(mut s.handle, b) or {
		// the write itself failed — the request never left; reconnect once.
		xcl_teardown_locked(mut s)
		if errn := xcl_connect_locked(mut s) {
			return cx.mk_null(), false, '', errn, false
		}
		net_h_write(mut s.handle, b) or {
			xcl_teardown_locked(mut s)
			return cx.mk_null(), false, '', xcl_unreachable(op, 'write: ${err.msg()}'), false
		}
	}
	// cx-platform-store#192: the loop beats while it waits (xcl_wait_beat_locked); its budget is
	// the idle time, in ms, of the 1 s ticks it counted
	mut idle := i64(0)
	mut wrote := sx_now_ms()
	xcl_wrote(mut s, 'a request (${op})')
	for idle < i64(budget) * xsp_idle_tick_ms {
		wrote = xcl_wait_beat_locked(mut s, wrote)
		w0 := sx_now_ms()
		match xcl_wait_frame_locked(mut s) {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.partial {
				continue
			}
			.whole {}
		}
		st, head, payload := xsp_read_frame_parts(mut s.handle, xcl_max_frame)
		match st {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.closed {
				sx_t192('client ${s.host}:${s.port} exchange (${op}) closed under it: the last write -${sx_now_ms() - s.last_wrote} ms, the last answer -${sx_now_ms() - s.last_used} ms')
				xcl_teardown_locked(mut s)
				return cx.mk_null(), false, '', xcl_unreachable(op, 'connection closed mid-exchange'), false
			}
			.frame {
				tcode := int(head[1])
				flags := head[10]
				// xsp_decode_at's refusals: an unknown type byte, a reserved flag bit (bits 2-7)
				if tcode < 1 || tcode >= xcl_frame_type_names.len || flags & 0xfc != 0 {
					xcl_teardown_locked(mut s)
					return cx.mk_null(), false, '', xcl_unreachable(op, 'broken framing'), false
				}
				binary := flags & 0x01 != 0
				// the payload value as xsp_decode_at's [payload] child carries it: none for an empty
				// binary payload, the text for a text one, the ast_bin parse (a parse failure is
				// broken framing, as there)
				mut pv := cx.mk_null()
				mut has := false
				if payload.len > 0 && binary {
					pv = cx.codec_parse_bytes_node('ast', payload) or {
						xcl_teardown_locked(mut s)
						return cx.mk_null(), false, '', xcl_unreachable(op, 'broken framing'), false
					}
					has = true
				} else if !binary {
					pv = code.bytes_string_node(payload.bytestr())
					has = true
				}
				mut fstream := u64(0)
				for i in 2 .. 10 {
					fstream = (fstream << 8) | u64(head[i])
				}
				if i64(fstream) != stream {
					continue // stream-0 advert / unrelated traffic
				}
				if tcode == 3 || tcode == 7 {
					s.last_used = time.now().unix_milli()
					ftype := xcl_frame_type_names[tcode]
					if !has {
						return cx.mk_null(), binary, ftype, xcl_unreachable(op, 'unreadable ${ftype} payload'), false
					}
					return pv, binary, ftype, cx.mk_null(), true
				}
				continue
			}
		}
	}
	xcl_teardown_locked(mut s)
	return cx.mk_null(), false, '', xcl_unreachable(op, 'reply timeout'), false
}

// xcl_exchange_frame is one exchange answering the reply or error frame
// itself (its payload not yet read), for a caller that reads a large reply's
// payload its own way (ft-search's hits); ok=false with the transport fault.
fn xcl_exchange_frame(rb &RemoteBackend, op string, verb string) (cx.Element, cx.Node, bool) {
	return xcl_exchange_frame_ticks(rb, op, verb, xcl_reply_ticks)
}

// xcl_exchange_frame_ticks is xcl_exchange_frame with its answer budget in 1 s idle ticks
fn xcl_exchange_frame_ticks(rb &RemoteBackend, op string, verb string, budget int) (cx.Element, cx.Node, bool) {
	if d := cap_guard('net', 'store xsp ${op}') {
		return cx.Element{}, d, false
	}
	if store_counting {
		xcl_exchanges++
	}
	sref := xcl_session(rb) or { return cx.Element{}, xcl_unreachable(op, 'no session'), false }
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if errn := xcl_ensure_locked(mut s) {
		return cx.Element{}, errn, false
	}
	s.next_stream++
	stream := s.next_stream
	b := sx_frame_text('request', stream, verb, false) or {
		return cx.Element{}, xcl_unreachable(op, 'frame encode'), false
	}
	net_h_write(mut s.handle, b) or {
		// the write itself failed — the request never left; reconnect once.
		xcl_teardown_locked(mut s)
		if errn := xcl_connect_locked(mut s) {
			return cx.Element{}, errn, false
		}
		net_h_write(mut s.handle, b) or {
			xcl_teardown_locked(mut s)
			return cx.Element{}, xcl_unreachable(op, 'write: ${err.msg()}'), false
		}
	}
	// cx-platform-store#192: the loop beats while it waits (xcl_wait_beat_locked); its budget is
	// the idle time, in ms, of the 1 s ticks it counted
	mut idle := i64(0)
	mut wrote := sx_now_ms()
	xcl_wrote(mut s, 'a request (${op})')
	for idle < i64(budget) * xsp_idle_tick_ms {
		wrote = xcl_wait_beat_locked(mut s, wrote)
		w0 := sx_now_ms()
		match xcl_wait_frame_locked(mut s) {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.partial {
				continue
			}
			.whole {}
		}
		st, raw := xsp_read_frame(mut s.handle, xcl_max_frame)
		match st {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.closed {
				xcl_teardown_locked(mut s)
				return cx.Element{}, xcl_unreachable(op, 'connection closed mid-exchange'), false
			}
			.frame {
				node := xsp_decode_at(raw, 0)
				if !node.is_element() {
					xcl_teardown_locked(mut s)
					return cx.Element{}, xcl_unreachable(op, 'broken framing'), false
				}
				fe := node.element()
				if fe.name != 'frame' {
					xcl_teardown_locked(mut s)
					return cx.Element{}, xcl_unreachable(op, 'broken framing'), false
				}
				if el_attr_str(fe, 'stream').i64() != stream {
					continue // stream-0 advert / unrelated traffic
				}
				ftype := el_attr_str(fe, 'type')
				if ftype == 'reply' || ftype == 'error' {
					s.last_used = time.now().unix_milli()
					return *fe, cx.mk_null(), true
				}
				continue
			}
		}
	}
	xcl_teardown_locked(mut s)
	return cx.Element{}, xcl_unreachable(op, 'reply timeout'), false
}

// xcl_stream sends one streaming verb (list/iter/query — subscribed
// UNBOUNDED: no window attr, so the server pushes the whole result set + eos)
// and returns the ordered event payload elements. Server-side faults ride
// back verbatim as (errn, true)-shaped: ok=true, err non-nil.
fn xcl_stream(rb &RemoteBackend, op string, verb string) ([]cx.Element, cx.Node, bool) {
	if d := cap_guard('net', 'store xsp ${op}') {
		return []cx.Element{}, d, false
	}
	sref := xcl_session(rb) or {
		return []cx.Element{}, xcl_unreachable(op, 'no session'), false
	}
	mut s := unsafe { &XspClientSession(sref) }
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	if errn := xcl_ensure_locked(mut s) {
		return []cx.Element{}, errn, false
	}
	s.next_stream++
	stream := s.next_stream
	b := sx_frame_text('request', stream, verb, false) or {
		return []cx.Element{}, xcl_unreachable(op, 'frame encode'), false
	}
	net_h_write(mut s.handle, b) or {
		xcl_teardown_locked(mut s)
		if errn := xcl_connect_locked(mut s) {
			return []cx.Element{}, errn, false
		}
		net_h_write(mut s.handle, b) or {
			xcl_teardown_locked(mut s)
			return []cx.Element{}, xcl_unreachable(op, 'write: ${err.msg()}'), false
		}
	}
	mut out := []cx.Element{}
	// cx-platform-store#192: the loop beats while it waits (xcl_wait_beat_locked); its budget is
	// the idle time, in ms, of the 1 s ticks it counted
	mut idle := i64(0)
	mut wrote := sx_now_ms()
	xcl_wrote(mut s, 'a request (${op})')
	// what a stream timeout says of the wait (cx-platform-store#192): the last frame on the stream,
	// the frames of other streams read meanwhile (a ping's pong), the pings written
	mut last_ev := wrote
	mut others := 0
	mut pings := 0
	mut it0 := i64(0)
	mut t_frames := 0
	mut t_bytes := i64(0)
	mut t_dropped := 0
	mut it1 := i64(0)
	mut it2 := i64(0)
	for idle < i64(xcl_stream_ticks) * xsp_idle_tick_ms {
		w1 := xcl_wait_beat_locked(mut s, wrote)
		if w1 != wrote {
			pings++
		}
		wrote = w1
		w0 := sx_now_ms()
		if it0 > 0 && w0 - it0 > 100 {
			sx_t192('client ${s.host}:${s.port} stream loop: one pass took ${w0 - it0} ms (the wait for a frame ${it1 - it0} ms, the frame read ${it2 - it1} ms, the rest ${w0 - it2} ms; ${out.len} events so far, ${s.handle.rbuf.len} bytes buffered)')
		}
		it0 = w0
		it1 = w0
		it2 = w0
		match xcl_wait_frame_locked(mut s) {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.partial {
				continue
			}
			.whole {}
		}
		it1 = sx_now_ms()
		st, raw := xsp_read_frame(mut s.handle, xcl_max_frame)
		it2 = sx_now_ms()
		match st {
			.idle {
				idle += xcl_idle_ms(w0)
				continue
			}
			.closed {
				sx_t192('client ${s.host}:${s.port} stream closed under it: ${out.len} events, the last frame on the stream -${sx_now_ms() - last_ev} ms, the last write -${sx_now_ms() - s.last_wrote} ms, ${pings} pings, ${others} frames of other streams, eof ${s.handle.eof}, read failed ${s.handle.read_failed}')
				xcl_teardown_locked(mut s)
				return []cx.Element{}, xcl_unreachable(op, 'connection closed mid-stream'), false
			}
			.frame {
				node := xsp_decode_at(raw, 0)
				if !node.is_element() {
					xcl_teardown_locked(mut s)
					return []cx.Element{}, xcl_unreachable(op, 'broken framing'), false
				}
				fe := node.element()
				if fe.name != 'frame' {
					xcl_teardown_locked(mut s)
					return []cx.Element{}, xcl_unreachable(op, 'broken framing'), false
				}
				t_frames++
				t_bytes += raw.len
				if el_attr_str(fe, 'stream').i64() != stream {
					others++
					continue
				}
				idle = 0 // progress — reset the idle budget
				last_ev = sx_now_ms()
				ftype := el_attr_str(fe, 'type')
				payload := xcl_frame_payload_node(fe) or {
					return []cx.Element{}, xcl_unreachable(op, 'unreadable ${ftype} payload'), false
				}
				if ftype == 'error' {
					s.last_used = time.now().unix_milli()
					return []cx.Element{}, payload, true
				}
				if ftype != 'event' {
					t_dropped++
					continue
				}
				if payload.is_element() {
					pe := payload.element()
					if pe.name == 'eos' {
						s.last_used = time.now().unix_milli()
						if sx_t192_on() {
							sx_t192('client ${s.host}:${s.port} stream ${stream} (${op}) ended: ${out.len} events, ${t_frames} frames ${t_bytes} bytes read, ${others} of other streams, ${pings} pings')
						}
						return out, store_null(), true
					}
					out << pe
				} else {
					t_dropped++
				}
			}
		}
	}
	// the wait's account is read before the teardown frees the handle
	why := 'stream timeout (${out.len} events, the last frame on the stream ${sx_now_ms() - last_ev} ms ago; ${others} frames of other streams, ${pings} pings in the wait; ${s.handle.rbuf.len} bytes buffered)'
	sx_t192('client ${s.host}:${s.port} stream ${stream} (${op}) ${why}: ${t_frames} frames ${t_bytes} bytes read, ${t_dropped} dropped unread')
	xcl_teardown_locked(mut s)
	return []cx.Element{}, xcl_unreachable(op, why), false
}

// ── the profile client arms (the same op shapes the retired store HTTP client /
//    grpc_client_* return, so cx-store(+xsp):// is a drop-in transport) ──────

// xcl_is_err reports whether a completed exchange carried a server-side
// failure value ([err …] or the PEP's [deny …] — both ride verbatim).
fn xcl_is_err(n cx.Node) bool {
	return is_err_value(n) || (n.is_element() && n.element().name == 'deny')
}

// xsp_client_get_alias reads the document an alias names in ONE exchange
// (store.md §6.2 get-alias-doc, cx-platform-store#61): (hash, text, err, ok,
// present) — present false is the daemon's asserted miss (absence).
fn xsp_client_get_alias(rb &RemoteBackend, name string) (string, string, cx.Node, bool, bool) {
	r, hash, err0, ok, present := xsp_client_get_alias_reply(rb, name)
	if !ok || !present {
		return '', '', err0, ok, present
	}
	text, err, tok := xsp_client_get_reply(r, hash)
	return hash, text, err, tok, tok
}

// xsp_client_get_alias_reply is xsp_client_get_alias's one exchange answering the daemon's reply
// node itself, unread, and the address it names: (reply, hash, err, ok, present); the reader of
// a get-alias-doc reads the document from it (gad_wire_reply, cx-platform-store#61)
fn xsp_client_get_alias_reply(rb &RemoteBackend, name string) (cx.Node, string, cx.Node, bool, bool) {
	r, ok := xcl_exchange(rb, 'get', '[get alias="${sw_msg_esc(name)}"]')
	if !ok {
		return store_null(), '', r, false, false
	}
	if xcl_is_err(r) {
		return store_null(), '', r, false, false
	}
	if r.is_element() && r.element().name == 'doc' && sw_attr(r.element(), 'present') != 'true'
		&& sw_attr(r.element(), 'alias') != '' {
		return store_null(), '', store_null(), true, false
	}
	hash := if r.is_element() { sw_attr(r.element(), 'hash') } else { '' }
	return r, hash, store_null(), true, true
}

fn xsp_client_get(rb &RemoteBackend, hash string) (string, cx.Node, bool) {
	r, ok := xcl_exchange(rb, 'get', '[get hash="${sw_msg_esc(hash)}"]')
	if !ok {
		return '', r, false
	}
	return xsp_client_get_reply(r, hash)
}

// xsp_client_get_reply reads a `get` reply for `hash` (the requested address)
fn xsp_client_get_reply(r cx.Node, hash string) (string, cx.Node, bool) {
	if xcl_is_err(r) {
		return '', r, false
	}
	if r.is_element() {
		re := r.element()
		if re.name == 'erased' {
			// §7b.1: the lawful-shred tombstone rides VERBATIM — the caller
			// sees the same [erased …] value a wire get answers.
			return render_canonical(r), store_null(), true
		}
		if re.name == 'doc' {
			if sw_attr(re, 'present') != 'true' {
				return '', mk_err('cx-err:CXER1121', 'E_STORE_NOT_FOUND: ${hash}'), false
			}
			body := sx_bytes_child(re, 'body') or {
				return '', xcl_unreachable('get', 'doc reply carries no body'), false
			}
			doc := cx.bin_to_doc(body) or {
				return '', xcl_unreachable('get', 'ast_bin decode: ${err.msg()}'), false
			}
			mut parts := []string{}
			for el in doc.elements {
				parts << render_canonical(el)
			}
			return parts.join('\n'), store_null(), true
		}
	}
	return '', xcl_unreachable('get', 'malformed reply'), false
}

fn xsp_client_put(rb &RemoteBackend, hash string, text string) cx.Node {
	doc := cx.parse(text) or {
		return mk_err('cx-err:CXER1120', 'E_STORE_INTEGRITY_MISMATCH: unparseable doc for put: ${err.msg()}')
	}
	bin := cx.emit_ast_bin(doc)
	r, ok := xcl_exchange(rb, 'put', '[put [body::bytes 0x${bin.hex()}]]')
	if !ok || xcl_is_err(r) {
		return r
	}
	return store_null()
}

// xsp_client_put_blob / xsp_client_get_blob — the F1' OPAQUE-document pair
// over the wire (S6, §4.1 put-blob/get-blob rows): raw bytes, byte-exact,
// identity = hash of the bytes as given; get-blob absence crosses the
// embedded surface's CXER1121 VERBATIM.
fn xsp_client_put_blob(rb &RemoteBackend, raw string) cx.Node {
	r, ok := xcl_exchange(rb, 'put-blob', '[put-blob [bytes::bytes 0x${raw.bytes().hex()}]]')
	if !ok || xcl_is_err(r) {
		return r
	}
	if r.is_element() && r.element().name == 'put-blob-result' {
		return store_str(sw_attr(r.element(), 'key'))
	}
	return xcl_unreachable('put-blob', 'malformed reply')
}

fn xsp_client_get_blob(rb &RemoteBackend, key string) cx.Node {
	r, ok := xcl_exchange(rb, 'get-blob', '[get-blob key="${sw_msg_esc(key)}"]')
	if !ok || xcl_is_err(r) {
		return r
	}
	if r.is_element() && r.element().name == 'blob' {
		b := sx_bytes_child(r.element(), 'bytes') or {
			return xcl_unreachable('get-blob', 'blob reply carries no bytes')
		}
		return store_str(b.bytestr())
	}
	return xcl_unreachable('get-blob', 'malformed reply')
}

fn xsp_client_has(rb &RemoteBackend, hash string) (bool, cx.Node, bool) {
	r, ok := xcl_exchange(rb, 'get', '[get hash="${sw_msg_esc(hash)}"]')
	if !ok || xcl_is_err(r) {
		return false, r, false
	}
	if r.is_element() {
		re := r.element()
		if re.name == 'erased' {
			return false, store_null(), true // erased ≠ present (§7b.1)
		}
		if re.name == 'doc' {
			return sw_attr(re, 'present') == 'true', store_null(), true
		}
	}
	return false, xcl_unreachable('get', 'malformed reply'), false
}

fn xsp_client_delete(rb &RemoteBackend, hash string) (bool, cx.Node, bool) {
	r, ok := xcl_exchange(rb, 'delete', '[delete hash="${sw_msg_esc(hash)}"]')
	if !ok || xcl_is_err(r) {
		return false, r, false
	}
	if r.is_element() && r.element().name == 'delete-result' {
		return sw_attr(r.element(), 'deleted') == 'true', store_null(), true
	}
	return false, xcl_unreachable('delete', 'malformed reply'), false
}

// xsp_client_list streams the daemon's doc-hash catalog ([hash "…"] events).
fn xsp_client_list(rb &RemoteBackend) ([]string, cx.Node, bool) {
	events, errn, ok := xcl_stream(rb, 'list', '[list]')
	if !ok || xcl_is_err(errn) {
		return []string{}, errn, false
	}
	mut out := []string{}
	for ev in events {
		if ev.name == 'hash' {
			for it in ev.items {
				h := sw_scalar(it)
				if store_is_doc_hash(h) {
					out << h
				}
			}
		}
	}
	return out, store_null(), true
}

// xsp_client_query collects the L97 flat-relation tuples from the streamed
// [result doc= source= MATCH] events — the wire frame IS the executor's
// tuple, so the client forwards each event verbatim (no reassembly).
fn xsp_client_query(rb &RemoteBackend, cxpath string) cx.Node {
	return xsp_client_query_class(rb, cxpath, '')
}

// xsp_client_query_class is xsp_client_query asking class `cls` ('' = the
// session's own class): the server decides it — a class the mount's lattice
// does not declare refuses CXER1148, one above the session's binding CXER1149
// (store.md §6.7 slice 2, cx-private#1939).
fn xsp_client_query_class(rb &RemoteBackend, cxpath string, cls string) cx.Node {
	cattr := if cls == '' { '' } else { ' class="${sw_msg_esc(cls)}"' }
	events, errn, ok := xcl_stream(rb, 'query', '[query path="${sw_msg_esc(cxpath)}"${cattr}]')
	if !ok || xcl_is_err(errn) {
		return errn
	}
	mut results := []cx.Node{}
	for ev in events {
		if ev.name != 'result' {
			continue
		}
		results << store_wire_result_node(ev)
	}
	return store_seq(results)
}

// xsp_client_iter reconstructs the local store-iter-docs shape from the
// streamed [doc hash="H" [body::bytes 0x…]] events.
fn xsp_client_iter(rb &RemoteBackend) cx.Node {
	events, errn, ok := xcl_stream(rb, 'iter', '[iter]')
	if !ok || xcl_is_err(errn) {
		return errn
	}
	mut entries := []cx.Node{}
	for ev in events {
		if ev.name != 'doc' {
			continue
		}
		body := sx_bytes_child(ev, 'body') or { continue }
		doc := cx.bin_to_doc(body) or { continue }
		mut inner := []cx.Node{}
		for el in doc.elements {
			inner << el
		}
		entries << cx.mk_element(cx.Element{
			name:  'entry'
			attrs: [cx.Attribute{
				name:  'hash'
				value: cx.sv_of(sw_attr(ev, 'hash'))
			}]
			items: inner
		})
	}
	return store_seq(entries)
}

// xsp_client_admin drives the admin verbs (status/gc are store-level; mounts/
// config-reload are daemon-level and need a DID-proven principal in open mode
// — the refusal rides verbatim). The reply IS the porcelain element.
// xsp_client_log reads the per-epoch history the session's class serves
// (the wire `log`: [advance epoch= plane= kind= key= pos= root=?] per epoch; below
// the top class by class address, store.md §6.7) as store-log's sequence.
fn xsp_client_log(rb &RemoteBackend) cx.Node {
	r, ok := xcl_exchange(rb, 'log', '[log]')
	if !ok || xcl_is_err(r) || !r.is_element() {
		return r
	}
	mut refs := []cx.Node{}
	for it in r.element().items {
		if it.is_element() && it.element().name == 'advance' {
			mut e := it.element()
			e.name = 'ref' // store-log's element (the wire's [advance …])
			refs << cx.mk_element(e)
		}
	}
	return store_seq(refs)
}

fn xsp_client_admin(rb &RemoteBackend, op string) cx.Node {
	verb := match op {
		'status' { '[status]' }
		'gc' { '[gc]' }
		'config-reload' { '[config-reload]' }
		else { '[mounts]' }
	}
	r, _ := xcl_exchange(rb, op, verb)
	return r // porcelain element on success; [err]/[deny] verbatim otherwise
}

fn xsp_client_modify(rb &RemoteBackend, hash string, action_text string) cx.Node {
	r, ok := xcl_exchange(rb, 'modify', '[modify hash="${sw_msg_esc(hash)}" [action ${action_text}]]')
	if !ok || xcl_is_err(r) {
		return r
	}
	if r.is_element() && r.element().name == 'modify-result' {
		nh := sw_attr(r.element(), 'new-hash')
		if store_is_doc_hash(nh) {
			return store_str(nh)
		}
	}
	return xcl_unreachable('modify', 'malformed reply')
}

// ── the object wire over the profile (the third ObjWireTransport impl) ──────
//
// RemoteObjectBackend speaks the store HTTP object-verb bodies (bare-hex h="…" /
// bytes="…" attrs, HTTP-ish statuses). The profile addresses objects with
// varint multihashes (h::bytes=0x…, the crypto-agility bijection) and answers
// typed [err] values. This transport is the adapter: op+body → profile verb,
// reply → store-HTTP-shaped body + synthesized status (200 ok; the err statuses
// mirror the store HTTP route's own mapping so store_objwire_err and the alias/ref
// callers classify identically across all three transports).

fn xcl_mh_of_hex(hex64 string) ?string {
	digest := hex.decode(hex64) or { return none }
	mh := cx.cx_multihash_encode('sha2-256', digest) or { return none }
	return mh.hex()
}

fn xcl_hex_of_mh(img string) ?string {
	if !img.starts_with('0x') {
		return none
	}
	mh := hex.decode(img[2..]) or { return none }
	_, digest := cx.cx_multihash_decode(mh) or { return none }
	return digest.hex()
}

// xcl_ow_status maps a completed exchange's failure value to the HTTP-ish
// status RemoteObjectBackend's callers classify on (the deleted store HTTP router's own wire
// mapping): 1114→409, 1121→404, 1131/deny→403, 1132/4713→429, else 500.
fn xcl_ow_status(errn cx.Node) int {
	if errn.is_element() && errn.element().name == 'deny' {
		return 403
	}
	code_s := svc_err_code(errn)
	return match code_s {
		'cx-err:CXER1114' { 409 }
		'cx-err:CXER1121' { 404 }
		'cx-err:CXER1131' { 403 }
		'cx-err:CXER1132', 'cx-err:CXER4713' { 429 }
		else { 500 }
	}
}

struct XspObjWireTransport {
	rb &RemoteBackend
}

// xsp_ow_body_parses counts the object-wire request texts this transport parses back
// (cx-platform-store#59/#60: a docs-put the client itself wrote as text was read back here,
// its documents' hex and all, and written out again; store_xsp_docs_put_direct_test.v)
__global (
	xsp_ow_body_parses u64
)

fn (t &XspObjWireTransport) send(op string, query string, body string) (int, string, bool) {
	if store_counting {
		xsp_ow_body_parses++
	}
	doc := cx.parse(body) or { return 0, 'unparseable object-wire body', false }
	if doc.elements.len == 0 || !doc.elements[0].is_element() {
		return 0, 'empty object-wire body', false
	}
	top := doc.elements[0].element()
	verb := match op {
		'objects-have', 'objects-get' {
			// [have|get [o h="hex"]…] → [<op> [o h::bytes=0x<mh>]…]
			mut sb := '[${op}'
			for it in top.items {
				if it.is_element() && it.element().name == 'o' {
					mh := xcl_mh_of_hex(sw_attr(it.element(), 'h')) or {
						return 0, 'bad object hash in ${op}', false
					}
					sb += ' [o h::bytes=0x${mh}]'
				}
			}
			sb + ']'
		}
		'objects-put' {
			// [put [o bytes="hex"]…] → [objects-put [o h::bytes=0x<mh> [bytes::bytes 0x…]]…]
			mut sb := '[objects-put'
			for it in top.items {
				if it.is_element() && it.element().name == 'o' {
					pb := hex.decode(sw_attr(it.element(), 'bytes')) or {
						return 0, 'bad object bytes in objects-put', false
					}
					digest := sha256.sum256(pb)
					mh := cx.cx_multihash_encode('sha2-256', digest[..]) or {
						return 0, 'multihash encode failed', false
					}
					sb += ' [o h::bytes=0x${mh.hex()} [bytes::bytes 0x${pb.hex()}]]'
				}
			}
			sb + ']'
		}
		'refs' {
			mut sb := '[refs'
			for it in top.items {
				if it.is_element() && it.element().name == 'k' {
					sb += ' [k key="${sw_msg_esc(sw_attr(it.element(), 'key'))}"]'
				}
			}
			sb + ']'
		}
		'refs-set' {
			// [refs-set [r key= root="hex" expect="hex|"]…] → multihash carriage;
			// expect="" (must-not-exist) rides as the empty string attr.
			mut sb := '[refs-set'
			for it in top.items {
				if it.is_element() && it.element().name == 'r' {
					mh := xcl_mh_of_hex(sw_attr(it.element(), 'root')) or {
						return 0, 'bad root hash in refs-set', false
					}
					sb += ' [r key="${sw_msg_esc(sw_attr(it.element(), 'key'))}" root::bytes=0x${mh}'
					if sw_has_attr(it.element(), 'expect') {
						exp := sw_attr(it.element(), 'expect')
						if exp == '' {
							sb += ' expect=""'
						} else {
							emh := xcl_mh_of_hex(exp) or {
								return 0, 'bad expect hash in refs-set', false
							}
							sb += ' expect="0x${emh}"'
						}
					}
					sb += ']'
				}
			}
			sb + ']'
		}
		'aliases', 'aliases-set' {
			body // same envelope both sides — the daemon's alias table speaks names+hashes
		}
		'docs-put' {
			// [docs-put durability=? errs=? [d alias=? body="hex"]…] →
			// [docs-put … [d alias=? [body::bytes 0x…]]…] (cx-platform-store#26)
			mut sb := '[docs-put'
			for an in ['durability', 'errs'] {
				if sw_has_attr(top, an) {
					sb += ' ${an}="${sw_msg_esc(sw_attr(top, an))}"'
				}
			}
			for it in top.items {
				if it.is_element() && it.element().name == 'd' {
					d := it.element()
					sb += if sw_has_attr(d, 'alias') {
						' [d alias="${sw_msg_esc(sw_attr(d, 'alias'))}" [body::bytes 0x${sw_attr(d, 'body')}]]'
					} else {
						' [d [body::bytes 0x${sw_attr(d, 'body')}]]'
					}
				}
			}
			sb + ']'
		}
		'log' {
			// stream 9: the peer-lineage read — same envelope both sides.
			body
		}
		else {
			return 0, 'unknown object-wire op ${op}', false
		}
	}
	r, ok := xcl_exchange(t.rb, op, verb)
	if !ok {
		// transport fault — the error text rides the body slot (#655 posture)
		return 0, render_canonical(r), false
	}
	if xcl_is_err(r) {
		return xcl_ow_status(r), render_canonical(r), true
	}
	// success — translate the reply back to the store-HTTP-shaped body the
	// RemoteObjectBackend readers consume.
	if !r.is_element() {
		return 500, '', true
	}
	re := r.element()
	match op {
		'objects-have' {
			// [have-result [o h::bytes=0x…]…] → [missing [o h="hex"]…]
			mut sb := '[missing'
			for it in re.items {
				if it.is_element() && it.element().name == 'o' {
					hx := xcl_hex_of_mh(sw_attr(it.element(), 'h')) or { continue }
					sb += ' [o h="${hx}"]'
				}
			}
			return 200, sb + ']', true
		}
		'objects-get' {
			// [get-result [o h::bytes [bytes::bytes 0x…]] | [o … erased=true]]
			//   → [objects [o h="hex" bytes="hex"]…] (absent/erased omitted —
			//     the erased marker means the bytes never cross, §7b.1)
			mut sb := '[objects'
			for it in re.items {
				if it.is_element() && it.element().name == 'o' {
					if sw_attr(it.element(), 'erased') == 'true' {
						continue
					}
					hx := xcl_hex_of_mh(sw_attr(it.element(), 'h')) or { continue }
					pb := sx_bytes_child(it.element(), 'bytes') or { continue }
					sb += ' [o h="${hx}" bytes="${pb.hex()}"]'
				}
			}
			return 200, sb + ']', true
		}
		'refs' {
			// [refs-result [r key= present= root::bytes=0x…]…] → [refs [r key= root="hex"]…]
			mut sb := '[refs'
			for it in re.items {
				if it.is_element() && it.element().name == 'r' && sw_attr(it.element(), 'present') == 'true' {
					hx := xcl_hex_of_mh(sw_attr(it.element(), 'root')) or { continue }
					sb += ' [r key="${sw_msg_esc(sw_attr(it.element(), 'key'))}" root="${hx}"]'
				}
			}
			return 200, sb + ']', true
		}
		'aliases' {
			return 200, render_canonical(r), true
		}
		else {
			// objects-put / refs-set / aliases-set: the result counters aren't
			// consumed — a clean exchange is the signal.
			return 200, render_canonical(r), true
		}
	}
	return 500, '', true
}

// xcl_docs_put_verb writes the wire `docs-put` request (xsp_store_profile.md §4.1) straight
// from the documents, in one builder: each document's framed ast_bin as a
// [body::bytes 0x…] child, its alias or none, the batch's durability / errs
// (cx-platform-store#59/#60: the request was written as a text of hex attrs, parsed back by
// send and written again, for every single write). The builder is sized once from the
// documents' images and their hex is written into it directly (#59: the image was hexed
// into a string of its own first, and the builder grew by doubling)
fn xcl_docs_put_verb(docs []cx.Node, names []string, durability string, errs string) string {
	mut bins := [][]u8{cap: docs.len}
	mut size := 16 + durability.len * 2 + errs.len * 2
	for i, d in docs {
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		size += 32 + names[i].len * 2 + bin.len * 2
		bins << bin
	}
	mut sb := strings.new_builder(size)
	sb.write_string('[docs-put')
	if durability != '' {
		sb.write_string(' durability="')
		sb.write_string(sw_msg_esc(durability))
		sb.write_u8(`"`)
	}
	if errs != '' {
		sb.write_string(' errs="')
		sb.write_string(sw_msg_esc(errs))
		sb.write_u8(`"`)
	}
	for i, bin in bins {
		if names[i] != '' {
			sb.write_string(' [d alias="')
			sb.write_string(sw_msg_esc(names[i]))
			sb.write_string('" [body::bytes 0x')
		} else {
			sb.write_string(' [d [body::bytes 0x')
		}
		xcl_write_hex(mut sb, bin)
		sb.write_string(']]')
	}
	sb.write_u8(`]`)
	return sb.str()
}

// xcl_write_hex writes `b` as lower-case hex into the builder (what b.hex() answers, with no
// string of its own)
fn xcl_write_hex(mut sb strings.Builder, b []u8) {
	digits := '0123456789abcdef'
	for c in b {
		sb.write_u8(digits[c >> 4])
		sb.write_u8(digits[c & 0x0f])
	}
}

// docs_put_node is one `docs-put` exchange written by xcl_docs_put_verb; the reply (or the
// daemon's refusal) is answered as the node it arrived as, never rendered to text for the
// caller to parse again. ok=false is a transport fault (its err node).
fn (t &XspObjWireTransport) docs_put_node(docs []cx.Node, names []string, durability string, errs string) (int, cx.Node, bool) {
	r, ok := xcl_exchange(t.rb, 'docs-put', xcl_docs_put_verb(docs, names, durability, errs))
	if !ok {
		return 0, r, false
	}
	if xcl_is_err(r) {
		return xcl_ow_status(r), r, true
	}
	return 200, r, true
}

// new_xsp_remote_object_backend builds the cx-store(+xsp):// CLIENT
// object-wire backend — the profile sibling of new_remote_object_backend
// (the store HTTP plane) and new_grpc_remote_object_backend (gRPC).
pub fn new_xsp_remote_object_backend(rb &RemoteBackend) &RemoteObjectBackend {
	return &RemoteObjectBackend{
		transport: ObjWireTransport(&XspObjWireTransport{
			rb: rb
		})
	}
}
