module fabric

import store
import identity {
	// cx-platform-identity, split to vcx/identity/ (module identity): fabric pins it (RULED: RS-24)
	session_kv,
}
import cxnet
import encoding.hex
import code {
	xsp_decode_at,
	xsp_payload_value,
	bus_attr,
	bus_attr_int,
	bus_compile_pattern,
	bus_empty,
	bus_err_value_of,
	bus_int,
	bus_map_entries,
	bus_map_value,
	bus_null,
	bus_plain_string,
	bus_seq,
	bus_str,
	el_attr_str,
	MatchEnv,
	NetHandle,
	apply_fn_value,
	arg_bytes,
	arg_string,
	secret_consume,
	bytes_node,
	crypto_random_octets,
	crypto_string_node,
	is_err_value,
	is_fn_value,
	mk_err,
	mk_err_attrs,
	net_arm_read_deadline,
	net_close_id,
	net_h_write,
	net_h_read_step,
	net_handle_id,
	net_mut_handle,
	x25519_clamp,
	x25519_scalar_base_mult,
	xsp_bin_frame_bytes
xsp_text_frame_bytes,
	xsp_type_code_of,
	render_node_to,
}
import xsp {
	xsp_auth_stdlib_builtin,
}

import cx
import strings
import sync
import time

// stdlib_fabric_remote.v — the REMOTE tier of the cx-fabric client surface
// (spec/03-approved/xap/fabric.md §15: `[$fabric:open URL|CFG]` → "embedded or
// remote"; issue #531 P3): `[$fabric:open "xsp://host:port" OPTS]` dials a
// `cx fabric-serve` daemon, runs the XSP-AUTH attach (M1–M4, the same
// calculus the served tier's engine tests drive), and returns a `[fabric]`
// handle whose verbs marshal onto the served wire — one client surface,
// two tiers, exactly as store's embedded/remote gradient.
//
// Wire discipline mirrors fabric_service.v verbatim (it is the same
// protocol): the attach phase rides BINARY (data-bin) stream-0 frames — the
// shipped $xsp-auth:* payload shape — and everything after establishment
// rides TEXT frames carrying canonical CX (lossless for event trees).
// Pushed `event` frames buffer client-side per subscription; `receive` is
// the batched pull over that buffer plus a deadline-bounded socket drain —
// so the embedded contract (pull is the primitive, §19.1) holds unchanged
// against a pushing server.
//
// CAPABILITY: the remote tier is NET-gated at the dial (`net-dial` /
// `net-dial-tls` are deny-by-default), the exact posture embedded fabric
// documents — a mem:// journal is capability-free, remote is gated by net.
//
// Authorization is the SERVER's (§11): the client forwards a caller's
// attribution entries verbatim and the daemon enforces the closed
// vocabulary — one enforcement point, never two.
//
// Predicate-fn patterns have no wire form (a fn value has no data-bin or
// canonical-text encoding) — a remote subscribe with one refuses loudly;
// the three data forms (topic atom / terminal-.* glob / head name) render
// as canonical text and travel.
//
// Concurrency: one socket per handle, and a FRAME ROUTER over it (#1771). No
// turn holds a lock across a wait or a callable. Three locks, always taken in
// this order and never while `mu` is held:
//   rmu — the socket's READ side. Whoever is waiting on the handle (a verb
//         awaiting its reply, a receive, a serve pump) takes it for ONE frame,
//         waiting for that frame's first byte no longer than its OWN remaining
//         deadline (at most one 1 s read tick), routes the frame and lets go.
//         A waiter that finds another reading waits on its own deadline: the
//         reader routes this waiter's frames too.
//   wmu — the socket's WRITE side: one whole frame per write.
//   mu  — the handle's STATE (the buffers, the reply slots, stream ids,
//         `open`): bookkeeping only, never held across socket I/O or a
//         callable.
// Routing: an `event` frame lands in its subscription's buffer, a pushed §12.1
// `request` in the serve queue, and a `reply`/`error` in the slot of the turn
// awaiting its stream id (a reply nobody awaits any more is dropped). So a
// pump never stands between a verb and its reply (#1650), a second pump is
// bounded by its own deadline, a responder callable runs with no lock held and
// may use its own handle, and a request is answered by its own handle's serve
// pump (#1771) — fabric.md §19.1 (each pull deadline-bounded) and §19 item 2
// ("a slow consumer never blocks a publisher") on the client side of the wire.

const fab_err_remote = 'cx-err:CXER4930' // E_FABRIC_REMOTE (dial/wire/timeout/refusal transport faults)

const fab_remote_max_frame = i64(16777216) // parity with the daemon's default max-frame-bytes; a peer that advertises none keeps it
const fab_err_frame_too_large = 'cx-err:CXER4939' // E_FABRIC_FRAME_TOO_LARGE (a frame above the connection's max-frame-bytes; not retried — RULED: FRAME-1)
const fab_remote_reply_ticks = 10 // reply budget: 10 × 1s read ticks
const fab_remote_read_tick_ms = i64(1000) // the longest one wait for a frame's first byte

@[heap]
struct FabricRemote {
mut:
	handle int
	open   bool
	mu     &sync.Mutex = unsafe { nil } // the handle's state (see Concurrency)
	rmu    &sync.Mutex = unsafe { nil } // the socket's read side, one frame at a time
	wmu    &sync.Mutex = unsafe { nil } // the socket's write side, one frame at a time
	// #1771 — the reply slots: stream ids a turn awaits, and the reply or
	// error frame the router delivered for each.
	want        map[i64]bool
	replies     map[i64]cx.Element
	net         &NetHandle = unsafe { nil }
	net_id      int
	url         string
	tenant      string
	principal   string // the attached identity (did, or the server's floor)
	responder   string // the daemon DID auth-finish verified
	next_stream i64
	// pushed-but-not-received entries, per server subscription id — the
	// client half of the §19.2 window (the server stops pushing at its
	// bound; whatever is pushed is buffered here until receive drains it).
	buf map[int][]cx.Node
	// §9.3 opts.upcast per server subscription id: the chain (claims or fns) is applied here, at
	// receive — a fn never travels, and the daemon delivers raw entries
	upcasts map[int]cx.Node
	// §12.1 request-reply: the responder callables this client registered
	// (per channel label — they NEVER travel; only the registration crossed
	// the wire) and the pushed-but-unserved request frames awaiting a
	// `serve` pump (pull stays the primitive, §19.1).
	responders map[string]cx.Node
	req_buf    []cx.Element
	// xsp.md §5 session state (#560), negotiated at open via the [session]
	// verb: `features` + `liveness_ms` drive the half-window auto-ping in
	// receive's drain loop (§5.1); `sub_windows` records windowed observe
	// subscriptions so receive auto-credits consumption (§5.2);
	// `last_write` is the write-idle clock the ping cadence reads.
	features    string
	liveness_ms i64
	// the daemon's pending window as its session reply advertised it
	// ([fabric-session pending-window=N], fabric.md §19.2; 0 = not
	// advertised): named on the handle, never guessed (connector#49)
	pending_window i64
	// the frame bound both ends keep (RULED: FRAME-1, cx-platform-fabric#20):
	// the daemon's [fabric-session max-frame-bytes=N], else 16 MiB; the
	// client reads within it and refuses to send a frame above it
	max_frame i64 = fab_remote_max_frame
	last_write  i64
	sub_windows map[int]int
	// UNSUB-1: the subscriptions this client released with `unsubscribe` —
	// a receive or ack on one refuses as the embedded tier's cancelled sub
	// does, a frame the daemon pushed before the release is dropped, and a
	// second close sends nothing.
	closed_subs map[int]bool
	// cx-platform-fabric#23: the read block every read of the socket fills
	// (the read side holds it, one reader at a time), and the length of the
	// last request frame this handle wrote — the next frame's first size, so
	// a run of like-sized publishes renders each into one block, no regrowth
	rblock   []u8
	req_hint int
	// cx-platform-fabric#32: a request turn's reply read looks at the socket
	// without parking for up to reply_spin_ns first (fab_remote_read_spin; 0
	// = never), set at open from CX_FABRIC_REPLY_SPIN_NS; rd_spins counts the
	// spins, rd_spin_hits the ones a frame ended
	reply_spin_ns i64
	rd_spins      i64
	rd_spin_hits  i64
	// #1790: secure writers waiting for the read side (guarded by mu). A TLS
	// write takes the read side, and a reader looping on its own deadline
	// re-takes the read side the instant it lets go — a mutex promises no
	// turn — so the router stands aside while a writer waits: the write goes
	// out within one read tick, never after the reader's whole deadline.
	wwait int
	// cx-platform-fabric#33 slice D: the 1 ms stand-aside sleeps this
	// handle's frame router took (fab_remote_tick), and its ticks.
	// Diagnostic only (CX_FABRIC_TRACE=1 prints them): plain increments
	// taken without fr.mu, so a racing tick may be lost; nothing reads them
	// for a decision.
	tick_sleeps i64
	ticks       i64
}

// fab_remote_maybe_ping sends a `ping` when the connection has been
// write-idle for half the negotiated liveness window (xsp.md §5.1) — the
// parked-consumer case: a standby group sibling blocked in receive must
// keep refreshing its liveness or the §19.3 sweeper deposes it. No-op
// before negotiation (an old daemon advertised nothing). The caller holds
// the read side (it is the reader that found the socket idle).
fn fab_remote_maybe_ping(mut fr FabricRemote) {
	if fr.liveness_ms <= 0 || !fr.features.contains('heartbeat') {
		return
	}
	if time.utc().unix_milli() - fr.last_write < fr.liveness_ms / 2 {
		return
	}
	b := xsp_text_frame_bytes('ping', 0, bus_null()) or { return }
	fab_remote_write(mut fr, b, true)
}

// fab_remote_write sends one whole frame under the write side. A TLS
// connection's context is not safe for a read and a write at once, so a
// secure handle's write also takes the read side (`holds_read`: the caller
// already holds it). False when the write failed — the caller tears down.
fn fab_remote_write(mut fr FabricRemote, b []u8, holds_read bool) bool {
	if isnil(fr.net) {
		return false // a closed id's stub has no socket (cx-platform-fabric#21)
	}
	serial := fr.net.secure && !holds_read
	if serial {
		fr.mu.lock()
		fr.wwait++
		fr.mu.unlock()
		fr.rmu.lock()
		fr.mu.lock()
		fr.wwait--
		fr.mu.unlock()
	}
	fr.wmu.lock()
	mut ok := true
	net_h_write(mut fr.net, b) or { ok = false }
	if ok {
		fr.last_write = time.utc().unix_milli()
	}
	fr.wmu.unlock()
	if serial {
		fr.rmu.unlock()
	}
	return ok
}

// fab_remote_is_open reads `open` under the state lock.
fn fab_remote_is_open(mut fr FabricRemote) bool {
	fr.mu.lock()
	o := fr.open
	fr.mu.unlock()
	return o
}

enum FabTick {
	frame  // one frame was read and routed
	idle   // nothing arrived within the waiter's budget (or one read tick)
	busy   // another waiter holds the read side; it routes this waiter's frames
	closed // the connection is gone
}

// fab_remote_tick advances the frame router by at most one frame for a
// waiter whose own deadline is `until_ms` (wall clock). With the read side
// free it reads ONE frame, waiting for the frame's first byte no longer than
// the waiter's remaining budget (and never past one read tick), routes it and
// releases the read side; with the read side taken it waits a millisecond
// and returns `busy`. `ping`: an idle tick refreshes the liveness window
// (§5.1 — receive's parked consumer).
fn fab_remote_tick(mut fr FabricRemote, until_ms i64, ping bool, spin_ns i64) FabTick {
	remaining := until_ms - time.utc().unix_milli()
	if remaining <= 0 {
		return .idle
	}
	fr.ticks++
	fr.mu.lock()
	writer_waits := fr.wwait > 0
	fr.mu.unlock()
	if writer_waits {
		// a secure write waits for the read side: stand aside (#1790)
		fr.tick_sleeps++
		time.sleep(time.millisecond)
		return .busy
	}
	if !fr.rmu.try_lock() {
		fr.tick_sleeps++
		time.sleep(time.millisecond)
		return .busy
	}
	if !fab_remote_is_open(mut fr) {
		fr.rmu.unlock()
		return .closed
	}
	st, raw := fab_remote_read_frame(mut fr, remaining, spin_ns)
	mut out := FabTick.idle
	match st {
		.idle {
			if ping {
				fab_remote_maybe_ping(mut fr)
			}
		}
		.closed {
			fab_remote_teardown(mut fr, true)
			out = .closed
		}
		.frame {
			fe_node := xsp_decode_at(raw, 0)
			if fe_node.is_element() {
				fr.mu.lock()
				fab_remote_route(mut fr, fe_node.element())
				fr.mu.unlock()
			}
			out = .frame
		}
	}
	fr.rmu.unlock()
	return out
}

// fab_remote_read_frame reads one frame for a waiter with `budget_ms` left.
// The wait for the frame's FIRST byte is the waiter's (at most one read
// tick); once a byte is in, the frame is read whole under the handle's
// ordinary 1 s tick and the frame reader's own lapse budget, so a short
// deadline never cuts a frame in half. The caller holds the read side.
// `spin_ns` > 0 (a turn awaiting its reply, cx-platform-fabric#32): the
// socket is looked at without parking for up to spin_ns before the read
// parks; what the spin read is the frame's start, the rest read as before.
fn fab_remote_read_frame(mut fr FabricRemote, budget_ms i64, spin_ns i64) (store.XspReadStatus, []u8) {
	if isnil(fr.net) {
		return store.XspReadStatus.closed, []u8{} // a closed id's stub (#21)
	}
	if fr.net.rbuf.len == 0 {
		if fr.rblock.len == 0 {
			fr.rblock = []u8{len: 4096}
		}
		if spin_ns > 0 {
			n := fab_remote_read_spin(mut fr, spin_ns)
			if n > 0 {
				unsafe {
					fr.net.rbuf << fr.rblock[..n]
				}
				fr.net.read_deadline_ms = fab_remote_read_tick_ms
				net_arm_read_deadline(mut fr.net)
				return store.xsp_read_frame(mut fr.net, fr.max_frame)
			}
		}
		tick := if budget_ms < fab_remote_read_tick_ms { budget_ms } else { fab_remote_read_tick_ms }
		fr.net.read_deadline_ms = if tick < 1 { i64(1) } else { tick }
		net_arm_read_deadline(mut fr.net)
		kind, rd := net_h_read_step(mut fr.net, mut fr.rblock)
		fr.net.read_deadline_ms = fab_remote_read_tick_ms
		match kind {
			.timeout {
				return store.XspReadStatus.idle, []u8{}
			}
			.eof {
				return store.XspReadStatus.closed, []u8{}
			}
			.data {
				unsafe {
					fr.net.rbuf << fr.rblock[..rd]
				}
			}
		}
	}
	return store.xsp_read_frame(mut fr.net, fr.max_frame)
}

// fab_text_frame_bytes is the frame xsp_text_frame_bytes encodes — version,
// type, the 8-byte stream id, flags 0 (a TEXT payload, not end of stream), no
// principal, the payload's length, the payload's canonical CX text (xsp.md
// §2) — written into ONE block: the header, then the text rendered straight
// after it, then the length put in its place (cx-platform-fabric#23). The
// shared encoder renders the text as a string, makes it a text node, copies
// it to octets, frames those, images the frame as a hex bytes value and reads
// the hex back: about 14 bytes a payload byte on every publish. HINT is a
// frame length like the expected one (the handle's last request), 0 = none.
fn fab_text_frame_bytes(ftype string, stream i64, payload cx.Node, hint int) ?[]u8 {
	tcode := xsp_type_code_of(ftype) or { return none }
	mut b := strings.new_builder(if hint > 0 { hint + hint / 8 + 64 } else { 256 })
	b << code.xsp_version
	b << tcode
	sid := u64(stream)
	for i := 7; i >= 0; i-- {
		b << u8(sid >> (u64(i) * 8))
	}
	b << u8(0) // flags: text, not the end of the stream
	b << u8(0) // principal length, high
	b << u8(0) // principal length, low
	b << u8(0) // the payload's length, four bytes, put in below
	b << u8(0)
	b << u8(0)
	b << u8(0)
	render_node_to(mut b, payload)
	n := u64(b.len - 17)
	if n > u64(4294967295) {
		return none
	}
	b[13] = u8(n >> 24)
	b[14] = u8(n >> 16)
	b[15] = u8(n >> 8)
	b[16] = u8(n)
	return unsafe { b.reuse_as_plain_u8_array() }
}

// fab_remote_route delivers one decoded frame. The caller holds fr.mu.
fn fab_remote_route(mut fr FabricRemote, fe cx.Element) {
	match el_attr_str(fe, 'type') {
		'event' {
			fab_remote_route_event(mut fr, fe)
		}
		'request' {
			fr.req_buf << fe // a pushed §12.1 call: served by the next serve pump
		}
		'reply', 'error' {
			sid := el_attr_str(fe, 'stream').i64()
			if sid in fr.want {
				fr.replies[sid] = fe
			}
		}
		else {}
	}
}

// fab_remote_forget drops a turn's reply slot (answered, timed out or failed).
fn fab_remote_forget(mut fr FabricRemote, sid i64) {
	fr.mu.lock()
	fr.want.delete(sid)
	fr.replies.delete(sid)
	fr.mu.unlock()
}

// fab_remote_lookup resolves a remote handle id (none = not a remote handle,
// caller falls through to the embedded registry).
fn fab_remote_lookup(id int) ?&FabricRemote {
	mut reg := fabric_reg()
	reg.rmu.lock()
	fr := reg.remotes[id] or {
		c := reg.closed[id] or {
			reg.rmu.unlock()
			return none
		}
		reg.rmu.unlock()
		return fab_remote_closed_stub(c)
	}
	reg.rmu.unlock()
	return fr
}

// FabClosedRemote — cx-platform-fabric#21: what a closed remote handle's id
// still answers with (its [fabric] element; every verb's E_FABRIC_HANDLE).
// The handle itself — its maps, socket and session state — goes with the
// close: keeping the whole FabricRemote per closed id held ~8 KB a cycle
// (a 1,000-cycle open / publish / close loop, client RSS, pconn-bus-c's
// read on cx-fix11).
struct FabClosedRemote {
	handle         int
	url            string
	tenant         string
	principal      string
	responder      string
	features       string
	pending_window i64
	max_frame      i64
}

// fab_remote_closed_stub — a closed handle for a closed id, built per lookup
// and not kept: open=false, so every verb answers as on the closed handle
fn fab_remote_closed_stub(c &FabClosedRemote) &FabricRemote {
	return &FabricRemote{
		handle:         c.handle
		open:           false
		mu:             sync.new_mutex()
		rmu:            sync.new_mutex()
		wmu:            sync.new_mutex()
		url:            c.url
		tenant:         c.tenant
		principal:      c.principal
		responder:      c.responder
		features:       c.features
		pending_window: c.pending_window
		max_frame:      c.max_frame
	}
}

fn fab_remote_elem(fr &FabricRemote) cx.Node {
	mut attrs := [
		bus_attr_int('handle', fr.handle),
		bus_attr('state', if fr.open { 'open' } else { 'closed' }),
		bus_attr('remote', fr.url),
		bus_attr('tenant', fr.tenant),
		bus_attr('responder', fr.responder),
		bus_attr('on-close', 'fabric/close'),
	]
	if fr.pending_window > 0 {
		attrs << bus_attr_int('pending-window', fr.pending_window)
	}
	attrs << bus_attr_int('max-frame-bytes', fr.max_frame)
	return cx.mk_element(cx.Element{
		name:  'fabric'
		attrs: attrs
	})
}

// ── open (dial + XSP-AUTH attach) ─────────────────────────────────────────

// fab_remote_url_is_remote reports whether an open target is the remote form.
pub fn fab_remote_url_is_remote(s string) bool {
	return s.starts_with('xsp://') || s.starts_with('xsps://')
}

// fabric_open_remote dials the daemon and attaches. OPTS (a map):
//   tenant     required — the mount to attach (§19.4 structural partition)
//   did, seed  the client identity (Ed25519 seed bytes); absent = anonymous
//              (admitted only by a floor-policy daemon)
//   responder  optional expected daemon DID — auth-finish always verifies the
//              responder's transcript signature; this additionally pins WHO
//   tls        optional map forwarded to the net dial (xsps:// form)
fn fabric_open_remote(url string, opts cx.Node) cx.Node {
	// cx-platform-fabric#33 slice D: CX_FABRIC_TRACE=1 stamps each turn of
	// the open (one [fab-trace side=client step=open …] line at its end)
	otr := store.fab_trace_on()
	mut ot := []i64{cap: if otr { 10 } else { 0 }}
	if otr {
		ot << time.sys_mono_now()
	}
	tenant := bus_map_value(opts, 'tenant') or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: remote open needs opts.tenant (the mount to attach)')
	}
	tenant_s := bus_plain_string(tenant) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: opts.tenant must be a string')
	}
	// scheme → transport (net's dial is the capability gate)
	mut dial_name := 'net-dial'
	mut dial_url := ''
	if url.starts_with('xsp://') {
		dial_url = 'tcp://' + url['xsp://'.len..]
	} else {
		dial_name = 'net-dial-tls'
		dial_url = 'tls://' + url['xsps://'.len..]
	}
	mut dial_args := [bus_str(dial_url)]
	if tls_opts := bus_map_value(opts, 'tls') {
		dial_args << cx.mk_map([session_kv('tls', tls_opts)])
	}
	sock := cxnet.net_dial_impl(dial_name, dial_args)
	if is_err_value(sock) {
		return sock // CXER0271 net denial / dial fault, verbatim
	}
	net_id := net_handle_id(sock) or {
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: dial returned no socket handle')
	}
	mut h := net_mut_handle(sock) or {
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: dial returned no socket handle')
	}
	h.read_deadline_ms = 1000
	if otr {
		ot << time.sys_mono_now() // dial
	}

	// M1: fresh nonce + X25519 ephemeral; identity from opts (or anonymous).
	nonce := crypto_random_octets(32) or {
		net_close_id(net_id)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: entropy unavailable')
	}
	eph_priv := crypto_random_octets(32) or {
		net_close_id(net_id)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: entropy unavailable')
	}
	mut sk := eph_priv.clone()
	x25519_clamp(mut sk)
	eph_pub := x25519_scalar_base_mult(sk)
	if otr {
		ot << time.sys_mono_now() // ephemeral key made
	}
	mut did := ''
	mut seed := []u8{}
	if v := bus_map_value(opts, 'did') {
		did = bus_plain_string(v) or { '' }
	}
	if v := bus_map_value(opts, 'seed') {
		// the seed may arrive as a `[?secret]` — the secrets seam's value,
		// CONSUMED here at the proof and never handed back (cxdm.md §12.3,
		// RULED: SEC-1 Letter 34.3; cx-private#1684) — holding bytes or the
		// seed's hex string; a plain value is read the same way.
		// A 64-hex-digit text is the 32-byte seed spelled in hex (how a
		// keystore holds it); anything else is the seed's bytes.
		raw := secret_consume(v) or { v }
		seed = arg_bytes(raw) or { []u8{} }
		if seed.len == 64 && seed.all(it.is_hex_digit()) {
			seed = hex.decode(seed.bytestr()) or { seed }
		}
	}
	if (did == '') != (seed.len == 0) {
		net_close_id(net_id)
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: remote open needs BOTH opts.did and opts.seed, or neither (anonymous)')
	}
	// §4.4a: semantic tokens are OFFERED inside the signed transcript — the
	// reference client speaks the full fabric set (xsp.md §5.0 surface 1).
	mut hello_items := [
		session_kv('nonce', bytes_node(nonce)),
		session_kv('eph', bytes_node(eph_pub)),
		session_kv('endpoint', crypto_string_node(url)),
		session_kv('offer-profiles', crypto_string_node('xap')),
		session_kv('offer-features', crypto_string_node('credit publish-batch resume rotate poll')),
	]
	if did != '' {
		hello_items << session_kv('did', crypto_string_node(did))
	}
	m1 := xsp_auth_stdlib_builtin('xsp-auth-hello', [
		cx.mk_map(hello_items),
	]) or {
		net_close_id(net_id)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: auth-hello unavailable')
	}
	if is_err_value(m1) {
		net_close_id(net_id)
		return m1
	}
	if otr {
		ot << time.sys_mono_now() // m1 built (entropy, x25519, hello)
	}
	m2 := fab_remote_attach_turn(mut h, net_id, m1) or { return err_from_attach(net_id) }
	if otr {
		ot << time.sys_mono_now() // m2 back
	}
	if is_err_value(m2) {
		net_close_id(net_id)
		return m2
	}
	// M3: prove (+ the attach request naming the tenant), anonymous when no key.
	mut prove_items := [
		session_kv('eph-priv', bytes_node(eph_priv)),
		session_kv('attach', cx.mk_element(cx.Element{
			name:  'attach'
			items: [
				cx.mk_element(cx.Element{
					name:  'tenant'
					items: [bus_str(tenant_s)]
				}),
				cx.mk_element(cx.Element{
					name:  'session'
					items: [bus_str('mirror')]
				}),
			]
		})),
	]
	if seed.len > 0 {
		prove_items << session_kv('key', bytes_node(seed))
	}
	m3 := xsp_auth_stdlib_builtin('xsp-auth-prove', [m1, m2, cx.mk_map(prove_items)]) or {
		net_close_id(net_id)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: auth-prove unavailable')
	}
	if is_err_value(m3) {
		net_close_id(net_id)
		return m3
	}
	if otr {
		ot << time.sys_mono_now() // m3 built (prove)
	}
	m4 := fab_remote_attach_turn(mut h, net_id, m3) or { return err_from_attach(net_id) }
	if otr {
		ot << time.sys_mono_now() // m4 back
	}
	if is_err_value(m4) {
		// the daemon's refusal (ANONYMOUS-REFUSED / TENANT / …), verbatim.
		net_close_id(net_id)
		return m4
	}
	// client-side proof the handshake established: auth-finish verifies the
	// responder transcript signature and key confirmation — never skipped.
	done := xsp_auth_stdlib_builtin('xsp-auth-finish', [m1, m2, m4,
		cx.mk_map([session_kv('eph-priv', bytes_node(eph_priv))])]) or {
		net_close_id(net_id)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: auth-finish unavailable')
	}
	if is_err_value(done) {
		net_close_id(net_id)
		return done
	}
	if otr {
		ot << time.sys_mono_now() // finish verified
	}
	mut responder := ''
	if done.is_element() {
		responder = el_attr_str(done.element(), 'responder')
	}
	if v := bus_map_value(opts, 'responder') {
		want := bus_plain_string(v) or { '' }
		if want != '' && want != responder {
			net_close_id(net_id)
			return mk_err(fab_err_remote,
				'E_FABRIC_REMOTE: daemon identity "${responder}" is not the pinned responder "${want}"')
		}
	}
	mut reg := fabric_reg()
	reg.next_id++
	mut fr := &FabricRemote{
		handle:    reg.next_id
		open:      true
		mu:        sync.new_mutex()
		rmu:       sync.new_mutex()
		wmu:       sync.new_mutex()
		want:      map[i64]bool{}
		replies:   map[i64]cx.Element{}
		net:       h
		net_id:    net_id
		url:       url
		tenant:    tenant_s
		principal:  if did != '' { did } else { 'anonymous' }
		responder:  responder
		buf:        map[int][]cx.Node{}
		upcasts:    map[int]cx.Node{}
		responders: map[string]cx.Node{}
		reply_spin_ns: fab_remote_reply_spin()
	}
	reg.rmu.lock()
	reg.remotes[fr.handle] = fr
	reg.rmu.unlock()
	if otr {
		ot << time.sys_mono_now() // handle registered
	}
	// xsp.md §5.0 (#560): feature negotiation is a post-attach session
	// query — never a mutation of the graduated XSP-AUTH M4 shape. An
	// older daemon answers with the unknown-verb refusal, which is
	// tolerated: features stay empty and this client simply neither
	// heartbeats nor credits (the pre-§5 posture, wire-compatible).
	sres := fab_remote_request(mut fr, cx.mk_element(cx.Element{ name: 'session' }))
	fr.mu.lock()
	if sres.is_element() {
		if sres.element().name == 'fabric-session' {
			fr.features = sres.element().attr('features')
			fr.liveness_ms = sres.element().attr('liveness-ms').i64()
			fr.pending_window = sres.element().attr('pending-window').i64()
			mf := sres.element().attr('max-frame-bytes').i64()
			if mf > 0 {
				fr.max_frame = mf
			}
		}
	}
	fr.mu.unlock()
	if otr {
		ot << time.sys_mono_now() // session reply
		fab_open_trace_line(ot, fr)
	}
	return fab_remote_elem(fr)
}

// fab_open_trace_line prints an open's stamps (cx-platform-fabric#33 slice
// D): t0 is the open's start on the monotonic clock the daemon's attach line
// also prints, each step its microseconds since t0
fn fab_open_trace_line(ot []i64, fr &FabricRemote) {
	names := ['dial', 'eph', 'm1', 'm2', 'm3', 'm4', 'fin', 'reg', 'sess']
	mut parts := []string{}
	for i, n in names {
		if i + 1 < ot.len {
			parts << '${n}=${(ot[i + 1] - ot[0]) / 1000}'
		}
	}
	eprintln('[fab-trace side=client step=open t0=${ot[0]} ${parts.join(' ')} ticks=${fr.ticks} sleeps=${fr.tick_sleeps} spins=${fr.rd_spins} spin-hits=${fr.rd_spin_hits}]')
}

fn err_from_attach(net_id int) cx.Node {
	net_close_id(net_id)
	return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: connection lost during attach')
}

// fab_remote_attach_turn sends one handshake message as a BINARY stream-0
// request frame and returns the reply/error payload element.
fn fab_remote_attach_turn(mut h NetHandle, net_id int, msg cx.Node) ?cx.Node {
	b := xsp_bin_frame_bytes('request', 0, msg) or {
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: frame encode failed')
	}
	net_h_write(mut h, b) or { return none }
	mut ticks := 0
	for ticks < fab_remote_reply_ticks {
		st, raw := store.xsp_read_frame(mut h, fab_remote_max_frame)
		match st {
			.idle {
				ticks++
				continue
			}
			.closed {
				return none
			}
			.frame {
				fe_node := xsp_decode_at(raw, 0)
				if !fe_node.is_element() {
					return none
				}
				fe := fe_node.element()
				payload := xsp_payload_value(fe) or { continue }
				ftype := el_attr_str(fe, 'type')
				if ftype == 'reply' {
					return payload
				}
				if ftype == 'error' {
					if payload.is_element() {
						return payload
					}
					return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: attach refused')
				}
				// anything else during attach is out of protocol — keep reading
			}
		}
	}
	return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: attach reply timeout')
}

// ── wire turns (established channel, text frames) ─────────────────────────

// fab_remote_parse_payload maps a TEXT frame payload back to a node: one
// parsed element, the empty node-set for `()` absence, or a scalar (`null`).
fn fab_remote_parse_payload(fe cx.Element) cx.Node {
	payload := xsp_payload_value(fe) or { return bus_null() }
	text := arg_string(payload) or { return payload }
	parsed := cx.parse(text) or {
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: unparseable reply payload: ${err.msg()}')
	}
	if parsed.elements.len == 0 {
		return bus_empty()
	}
	return parsed.elements[0]
}

// fab_remote_route_event buffers a pushed frame under its subscription id.
fn fab_remote_route_event(mut fr FabricRemote, fe cx.Element) {
	sid := int(el_attr_str(fe, 'stream').i64())
	if sid in fr.closed_subs {
		return // pushed before the release reached the daemon (UNSUB-1)
	}
	entry := fab_remote_parse_payload(fe)
	if entry.is_sequence_node() {
		return
	}
	mut lst := fr.buf[sid] or { []cx.Node{} }
	lst << entry
	fr.buf[sid] = lst
}

// fab_remote_request performs one verb turn: send the request as a text
// frame, run the frame router until ITS reply/error is routed to its slot
// (events and pushed request frames buffer, never drop), and return the
// parsed payload. The caller holds no lock.
fn fab_remote_request(mut fr FabricRemote, verb cx.Node) cx.Node {
	return fab_remote_request_deadline(mut fr, verb, i64(fab_remote_reply_ticks) * 1000)
}

// fab_remote_request_deadline is the deadline-parameterized turn — the §12.1
// `request` verb passes the caller's deadline; every other verb uses the
// fixed reply budget. A lapsed deadline is the request-timeout refusal. The
// reply slot is claimed BEFORE the frame is written, so a reply the router
// reads the instant it lands is never dropped as unawaited.
fn fab_remote_request_deadline(mut fr FabricRemote, verb cx.Node, deadline_ms i64) cx.Node {
	tr := store.fab_trace_on()
	mut vname := ''
	if tr {
		if verb.is_element() {
			vname = verb.element().name
		}
	}
	t0 := time.sys_mono_now()
	fr.mu.lock()
	if !fr.open {
		fr.mu.unlock()
		return mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric')
	}
	fr.next_stream++
	sid := fr.next_stream
	fr.want[sid] = true
	fr.mu.unlock()
	b := fab_text_frame_bytes('request', sid, verb, fr.req_hint) or {
		fab_remote_forget(mut fr, sid)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: frame encode failed')
	}
	// RULED: FRAME-1 (cx-platform-fabric#20): a frame above the connection's
	// bound is refused here, before a byte is sent — the daemon would drop the
	// connection on its header; the handle stays usable
	if i64(b.len - 17) > fr.max_frame {
		fab_remote_forget(mut fr, sid)
		return mk_err_attrs(fab_err_frame_too_large,
			'E_FABRIC_FRAME_TOO_LARGE: a frame payload of ${b.len - 17} octets is above this connection\'s max-frame-bytes ${fr.max_frame} (not sent; not retried)',
			[bus_attr_int('size', b.len - 17), bus_attr_int('bound', fr.max_frame)])
	}
	// req_hint is written outside fr.mu on purpose: it is only the capacity
	// the next request frame's block starts at (fab_text_frame_bytes grows
	// the block when the frame is longer), so a stale or torn value from a
	// concurrent publish on this handle costs at most one regrow, never bytes
	fr.req_hint = b.len
	t_encoded := time.sys_mono_now()
	if !fab_remote_write(mut fr, b, false) {
		fab_remote_forget(mut fr, sid)
		fab_remote_teardown(mut fr, false)
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: connection lost (write)')
	}
	t_written := time.sys_mono_now()
	write_wall := if tr { fab_trace_wall_us() } else { i64(0) }
	until := time.utc().unix_milli() + deadline_ms
	for {
		fr.mu.lock()
		if fe := fr.replies[sid] {
			fr.replies.delete(sid)
			fr.want.delete(sid)
			fr.mu.unlock()
			if tr {
				t_frame := time.sys_mono_now()
				frame_wall := fab_trace_wall_us()
				out := fab_remote_parse_payload(fe)
				eprintln('[fab-trace side=client verb=${vname} sid=${sid} req-bytes=${b.len} write-wall-us=${write_wall} reply-wall-us=${frame_wall} encode-us=${(t_encoded - t0) / 1000} write-us=${(t_written - t_encoded) / 1000} wait-us=${(t_frame - t_written) / 1000} parse-us=${(time.sys_mono_now() - t_frame) / 1000}]')
				return out
			}
			return fab_remote_parse_payload(fe)
		}
		open := fr.open
		fr.mu.unlock()
		if !open {
			fab_remote_forget(mut fr, sid)
			return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: connection lost (read)')
		}
		if time.utc().unix_milli() >= until {
			break
		}
		fab_remote_tick(mut fr, until, false, fr.reply_spin_ns)
	}
	fab_remote_forget(mut fr, sid)
	return mk_err(fab_err_req_timeout, 'E_FABRIC_REQUEST_TIMEOUT: no reply within ${deadline_ms} ms')
}

// fab_remote_teardown marks the handle closed and closes its socket — once.
// The socket is closed with BOTH sides held, so no reader or writer is inside
// it (`holds_read`: the caller is the reader that found the connection gone).
fn fab_remote_teardown(mut fr FabricRemote, holds_read bool) {
	fr.mu.lock()
	was_open := fr.open
	fr.open = false
	fr.mu.unlock()
	if !was_open {
		return
	}
	if !holds_read {
		fr.rmu.lock()
	}
	fr.wmu.lock()
	net_close_id(fr.net_id)
	fr.wmu.unlock()
	if !holds_read {
		fr.rmu.unlock()
	}
}

// ── remote verb implementations ───────────────────────────────────────────

// fab_publish_verb builds the wire [publish stream=… [event …] [attribution …]]
// verb — attribution entries forward VERBATIM (the daemon owns the closed
// vocabulary, §11, and refuses loudly; one enforcement point, not two).
fn fab_publish_verb(stream string, event cx.Node, att cx.Node) cx.Node {
	mut items := [
		cx.mk_element(cx.Element{
			name:  'event'
			items: [event]
		}),
	]
	if entries := bus_map_entries(att) {
		if entries.len > 0 {
			// the WIRE frame is element-shaped: project each map entry back
			// onto its `[key value]` child.
			mut att_items := []cx.Node{cap: entries.len}
			for e in entries {
				att_items << cx.mk_element(cx.Element{
					name:  e.key_str()
					items: [e.value]
				})
			}
			items << cx.mk_element(cx.Element{
				name:  'attribution'
				items: att_items
			})
		}
	}
	return cx.mk_element(cx.Element{
		name:  'publish'
		attrs: [bus_attr('stream', stream)]
		items: items
	})
}

fn fab_remote_publish(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: publish expects ($fabric, $stream, $event, $attribution)')
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	if !args[2].is_element() {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: event must be an element')
	}
	att := if args.len > 3 { args[3] } else { cx.mk_empty_map() }
	verb := fab_publish_verb(stream, args[2], att)
	return fab_remote_request(mut fr, verb)
}

// fab_remote_publish_pipeline appends N events to one stream, preferring
// the negotiated `publish-batch` frame (#607: ONE request, ONE
// receipt-batch, atomic validation) and falling back to the #593
// send-all-then-collect pipeline — against daemons that predate the
// feature, when per-event attributions differ (the batch frame carries
// one), or to ISOLATE a poison event after a batch-validation refusal.
// Returns one receipt-or-err per event, in order; per-event fail-closed.
fn fab_remote_publish_pipeline(mut fr FabricRemote, stream string, events []cx.Node, atts []cx.Node) []cx.Node {
	if events.len > 1 && fr.features.contains('publish-batch') && fab_atts_uniform_empty(atts) {
		out, decided := fab_remote_publish_batch_frame(mut fr, stream, events)
		if decided {
			return out
		}
		// validation refusal: retry as pipelined singles so a poison event
		// refuses alone and its batch-mates land (§3.1.2 skip-and-ack).
	}
	return fab_remote_publish_pipelined(mut fr, stream, events, atts)
}

// fab_atts_uniform_empty reports whether every attribution map is empty —
// the served-tier norm (the session principal commits; a claimed actor
// refuses, §4.8), and the precondition for the single-attribution batch
// frame.
fn fab_atts_uniform_empty(atts []cx.Node) bool {
	for a in atts {
		if entries := bus_map_entries(a) {
			if entries.len > 0 {
				return false
			}
		}
	}
	return true
}

// fab_remote_publish_batch_frame sends ONE [publish-batch …] verb and maps
// the reply onto per-event receipts. decided=false means the caller should
// isolate via the pipelined path (a batch-validation refusal — nothing
// appended). An append-time FAULT reply carries landed=k (+first=F): the
// stream holds exactly k entries of this batch, so the first k get
// synthesized receipts and the rest carry the fault (fold exactly the
// truth, §3.1.1).
fn fab_remote_publish_batch_frame(mut fr FabricRemote, stream string, events []cx.Node) ([]cx.Node, bool) {
	mut items := []cx.Node{cap: events.len}
	for ev in events {
		items << cx.mk_element(cx.Element{
			name:  'event'
			items: [ev]
		})
	}
	verb := cx.mk_element(cx.Element{
		name:  'publish-batch'
		attrs: [bus_attr('stream', stream)]
		items: items
	})
	r := fab_remote_request(mut fr, verb)
	mut out := []cx.Node{len: events.len, init: cx.mk_element(cx.Element{})}
	if r.is_element() {
		if r.element().name == 'receipt-batch' {
			first := r.element().attr('first').i64()
			for i in 0 .. events.len {
				out[i] = cx.mk_element(cx.Element{
					name:  'receipt'
					attrs: [
						bus_attr_int('seq', first + i64(i)),
						bus_attr('stream', stream),
					]
				})
			}
			return out, true
		}
		if is_err_value(r) {
			if r.element().has_attr('landed') {
				landed := int(r.element().attr('landed').i64())
				first := r.element().attr('first').i64()
				for i in 0 .. events.len {
					if i < landed {
						out[i] = cx.mk_element(cx.Element{
							name:  'receipt'
							attrs: [
								bus_attr_int('seq', first + i64(i)),
								bus_attr('stream', stream),
							]
						})
					} else {
						out[i] = r
					}
				}
				return out, true
			}
			// validation refusal — nothing appended; isolate via singles.
			return out, false
		}
	}
	// unrecognized reply shape: fall back to singles (fail-safe).
	return out, false
}

// fab_remote_publish_pipelined is the #593 send-all-then-collect lane:
// every publish frame is sent BEFORE any reply is read, then the replies
// collect by stream id — the connection is a single ordered channel, so
// receipts arrive in send order (out-of-band event/request frames buffer
// exactly as in fab_remote_request_deadline, never drop).
fn fab_remote_publish_pipelined(mut fr FabricRemote, stream string, events []cx.Node, atts []cx.Node) []cx.Node {
	mut out := []cx.Node{len: events.len, init: cx.mk_element(cx.Element{})}
	// claim every reply slot before the first frame leaves (#1771).
	mut sids := []i64{len: events.len, init: i64(-1)}
	fr.mu.lock()
	if !fr.open {
		fr.mu.unlock()
		for i in 0 .. events.len {
			out[i] = mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric')
		}
		return out
	}
	for i in 0 .. events.len {
		fr.next_stream++
		sids[i] = fr.next_stream
		fr.want[sids[i]] = true
	}
	fr.mu.unlock()
	// send phase — all frames before any read.
	for i, ev in events {
		verb := fab_publish_verb(stream, ev, atts[i])
		b := fab_text_frame_bytes('request', sids[i], verb, fr.req_hint) or {
			out[i] = mk_err(fab_err_remote, 'E_FABRIC_REMOTE: frame encode failed')
			fab_remote_forget(mut fr, sids[i])
			sids[i] = -1
			continue
		}
		if !fab_remote_write(mut fr, b, false) {
			for j := 0; j < events.len; j++ {
				if j >= i || sids[j] >= 0 {
					if sids[j] >= 0 {
						fab_remote_forget(mut fr, sids[j])
					}
					out[j] = mk_err(fab_err_remote, 'E_FABRIC_REMOTE: connection lost (write)')
					sids[j] = -1
				}
			}
			fab_remote_teardown(mut fr, false)
			return out
		}
	}
	// collect phase — replies match by stream id in their slots; a generous
	// per-batch budget (the fixed reply budget + 50ms per frame) bounds a
	// silent peer.
	mut pending := map[i64]int{}
	for i, sid in sids {
		if sid >= 0 {
			pending[sid] = i
		}
	}
	until := time.utc().unix_milli() + i64(fab_remote_reply_ticks) * 1000 + i64(events.len) * 50
	for pending.len > 0 {
		mut answered := []i64{}
		fr.mu.lock()
		for sid, idx in pending {
			if fe := fr.replies[sid] {
				out[idx] = fab_remote_parse_payload(fe)
				fr.replies.delete(sid)
				fr.want.delete(sid)
				answered << sid
			}
		}
		open := fr.open
		fr.mu.unlock()
		for sid in answered {
			pending.delete(sid)
		}
		if pending.len == 0 {
			break
		}
		if !open {
			for sid, idx in pending {
				fab_remote_forget(mut fr, sid)
				out[idx] = mk_err(fab_err_remote, 'E_FABRIC_REMOTE: connection lost (read)')
			}
			return out
		}
		if time.utc().unix_milli() >= until {
			break
		}
		fab_remote_tick(mut fr, until, false, fr.reply_spin_ns)
	}
	for sid, idx in pending {
		fab_remote_forget(mut fr, sid)
		out[idx] = mk_err(fab_err_req_timeout, 'E_FABRIC_REQUEST_TIMEOUT: no publish receipt within the batch budget')
	}
	return out
}

fn fab_remote_subscribe(mut fr FabricRemote, args []cx.Node, observe bool) cx.Node {
	if args.len < 3 {
		verb := if observe { 'observe' } else { 'subscribe' }
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: ${verb} expects ($fabric, $stream, $pattern)')
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	pat, perr, pok := bus_compile_pattern(args[2])
	if !pok {
		return perr
	}
	if pat.kind == .pred {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: a predicate-fn pattern has no wire form — remote subscriptions carry the data forms (topic atom / terminal-.* glob / head name); apply predicates over the received entries')
	}
	mut attrs := [bus_attr('stream', stream)]
	mut window := 0
	mut upcast := cx.mk_null()
	mut has_upcast := false
	if args.len > 3 {
		opts := args[3]
		if _ := bus_map_entries(opts) {
			if !observe {
				if v := bus_map_value(opts, 'group') {
					if s := fab_arg_string(v) {
						attrs << bus_attr('group', s)
					}
				}
				// §9.1 policy keys forward verbatim — the daemon owns validation,
				// grant checks, and group-state reconciliation (one enforcement
				// point, never two).
				if v := bus_map_value(opts, 'max-deliveries') {
					if iv := fab_arg_int(v) {
						attrs << bus_attr_int('max-deliveries', iv)
					}
				}
				if v := bus_map_value(opts, 'dlq') {
					if s := fab_arg_string(v) {
						attrs << bus_attr('dlq', s)
					}
				}
			}
			// `from` is the §5.3 explicit resume cursor — observe-mode
			// re-subscribes with its last processed seq + 1 (the daemon
			// refuses it on group subs, where the committed offset rules).
			if v := bus_map_value(opts, 'from') {
				if iv := fab_arg_int(v) {
					attrs << bus_attr_int('from', iv)
				}
			}
			if v := bus_map_value(opts, 'upcast') {
				upcast = v
				has_upcast = true
			}
			// `window` is the §5.2 credit window declaration; forwarded
			// verbatim (the daemon clamps to its pending-window ceiling).
			if v := bus_map_value(opts, 'window') {
				if iv := fab_arg_int(v) {
					window = int(iv)
					attrs << bus_attr_int('window', iv)
				}
			}
		}
	}
	verb := cx.mk_element(cx.Element{
		name:  if observe { 'observe' } else { 'subscribe' }
		attrs: attrs
		items: [
			cx.mk_element(cx.Element{
				name:  'pattern'
				items: [args[2]]
			}),
		]
	})
	r := fab_remote_request(mut fr, verb)
	if is_err_value(r) {
		return r
	}
	// rewrap: the daemon's [fabric-sub id=…] gains this handle's handle= so
	// the one client surface routes receive/ack back here.
	if r.is_element() {
		if r.element().name == 'fabric-sub' {
			// a windowed observe sub auto-credits from receive (§5.2) —
			// record it, but only when the daemon negotiated `credit`.
			fr.mu.lock()
			if observe && window > 0 && fr.features.contains('credit') {
				fr.sub_windows[int(r.element().attr('id').i64())] = window
			}
			if has_upcast {
				fr.upcasts[int(r.element().attr('id').i64())] = upcast
			}
			fr.mu.unlock()
			mut out_attrs := [bus_attr_int('handle', fr.handle)]
			out_attrs << r.element().attrs
			return cx.mk_element(cx.Element{
				name:  'fabric-sub'
				attrs: out_attrs
			})
		}
	}
	return r
}

fn fab_remote_receive(mut fr FabricRemote, args []cx.Node) cx.Node {
	sid := fab_sub_id_of(args[0]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric-sub] handle')
	}
	mut max := i64(-1)
	mut deadline_ms := i64(0)
	if args.len > 1 {
		opts := args[1]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'max') {
				if iv := fab_arg_int(v) {
					if iv < 1 {
						return mk_err(fab_err_arg_invalid,
							'E_FABRIC_ARG_INVALID: max must be a positive int')
					}
					max = iv
				}
			}
			if v := bus_map_value(opts, 'deadline') {
				if iv := fab_arg_int(v) {
					if iv < 0 {
						return mk_err(fab_err_arg_invalid,
							'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
					}
					deadline_ms = iv
				}
			}
		}
	}
	// the deadline runs from the CALL and is THIS pull's alone (§19.1, #1771):
	// another pull reading the socket routes this subscription's frames into
	// its buffer, and never holds this one past its own deadline.
	until := time.utc().unix_milli() + deadline_ms
	mut out := []cx.Node{}
	fr.mu.lock()
	if !fr.open {
		fr.mu.unlock()
		return mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric')
	}
	if sid in fr.closed_subs {
		fr.mu.unlock()
		return mk_err(fab_err_handle, 'E_FABRIC_HANDLE: subscription ${sid} is cancelled')
	}
	fab_remote_drain_buf(mut fr, sid, max, mut out)
	fr.mu.unlock()
	mut polled := false
	if deadline_ms == 0 && (max < 0 || i64(out.len) < max) && fr.features.contains('poll') {
		// cx-platform-fabric#15 (RULED: POLL-1): the poll is a TURN — the
		// daemon handles [poll sub=N] after every earlier frame of this
		// connection and the deliveries they queued, and answers (null)
		// right behind the frames of the pass that follows; the turn's own
		// read routes those frames into the buffer before the reply returns.
		// Against a daemon without the feature the poll stays as below.
		pr := fab_remote_request(mut fr, cx.mk_element(cx.Element{
			name:  'poll'
			attrs: [bus_attr_int('sub', sid)]
		}))
		if is_err_value(pr) {
			return pr
		}
		polled = true
		fr.mu.lock()
		fab_remote_drain_buf(mut fr, sid, max, mut out)
		fr.mu.unlock()
	}
	// cx-platform-fabric#20 (S10d): a receive that sees its connection close
	// answers CXER4930 'connection lost (read)', never an empty or short batch
	// a consumer would read as a quiet stream. The entries this call drained
	// are not acked, so a group hands them again on the next connection.
	mut lost := false
	if deadline_ms == 0 && !polled {
		// a poll (deadline=0) takes what has already ARRIVED, as the embedded
		// tier answers what is already committed: frames sitting in the socket
		// are read with a 1 ms first-byte budget each — never a wait for one
		// still on its way — until the socket is quiet or max is met. Before
		// this a deadline=0 receive drained the handle's buffer only and never
		// read the socket, so a poll loop missed every event (the XAP2b
		// reader's T2b, fabric.md §19.1, RULED: STREAM-1).
		for max < 0 || i64(out.len) < max {
			t := fab_remote_tick(mut fr, time.utc().unix_milli() + 1, false, 0)
			fr.mu.lock()
			fab_remote_drain_buf(mut fr, sid, max, mut out)
			fr.mu.unlock()
			if t == .closed {
				lost = true
			}
			if t != .frame {
				break
			}
		}
	}
	// deadline-bounded socket drain: pushed frames land in buffers; stop on
	// a quiet socket once something arrived, on max, or on the deadline.
	for (max < 0 || i64(out.len) < max) && time.utc().unix_milli() < until {
		t := fab_remote_tick(mut fr, until, true, 0)
		fr.mu.lock()
		open := fr.open
		fab_remote_drain_buf(mut fr, sid, max, mut out)
		fr.mu.unlock()
		if !open || t == .closed {
			lost = true
			break
		}
		if out.len > 0 && t != .frame {
			break
		}
	}
	if lost {
		return mk_err(fab_err_remote, 'E_FABRIC_REMOTE: connection lost (read)')
	}
	// windowed observe (§5.2): consumption IS the replenishment — grant one
	// credit per entry handed to the app, so the server's balance tracks
	// what the application has actually taken (never the socket buffer).
	fr.mu.lock()
	windowed := sid in fr.sub_windows
	fr.mu.unlock()
	if out.len > 0 && windowed {
		// binary frame: the credit payload is a data-bin integer (§5.2).
		if b := xsp_bin_frame_bytes('credit', i64(sid), bus_int(i64(out.len))) {
			fab_remote_write(mut fr, b, false)
		}
	}
	if out.len == 0 {
		return bus_empty()
	}
	return bus_seq(out)
}

fn fab_remote_drain_buf(mut fr FabricRemote, sid int, max i64, mut out []cx.Node) {
	mut lst := fr.buf[sid] or { return }
	for lst.len > 0 && (max < 0 || i64(out.len) < max) {
		out << lst[0]
		lst = lst[1..].clone()
	}
	if lst.len == 0 {
		fr.buf.delete(sid)
	} else {
		fr.buf[sid] = lst
	}
}

fn fab_remote_ack(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: ack expects ($sub, $seq)')
	}
	sid := fab_sub_id_of(args[0]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: not a [fabric-sub] handle')
	}
	seq := fab_arg_int(args[1]) or {
		return mk_err(fab_err_offset, 'E_FABRIC_OFFSET: ack seq must be an int')
	}
	fr.mu.lock()
	cancelled := sid in fr.closed_subs
	fr.mu.unlock()
	if cancelled {
		return mk_err(fab_err_handle, 'E_FABRIC_HANDLE: subscription ${sid} is cancelled')
	}
	verb := cx.mk_element(cx.Element{
		name:  'ack'
		attrs: [bus_attr_int('sub', sid), bus_attr_int('seq', seq)]
	})
	return fab_remote_request(mut fr, verb)
}

// fab_remote_unsubscribe releases one subscription this handle opened
// (fabric.md §13.1, RULED: UNSUB-1): the sub is marked closed first — its
// buffered entries and any frame still in flight are dropped, a receive or
// ack on it refuses — then `[unsubscribe sub=N]` crosses the wire, so the
// daemon releases it and hands a group stream it held to a live sibling. The
// handle stays open. Idempotent on the client: a sub already released sends
// nothing. On a handle whose connection is gone there is nothing to send — the
// daemon released every subscription of the connection when it dropped.
fn fab_remote_unsubscribe(mut fr FabricRemote, sid int) cx.Node {
	fr.mu.lock()
	if sid in fr.closed_subs {
		fr.mu.unlock()
		return bus_null()
	}
	fr.closed_subs[sid] = true
	fr.buf.delete(sid)
	fr.sub_windows.delete(sid)
	open := fr.open
	fr.mu.unlock()
	if !open {
		return bus_null()
	}
	verb := cx.mk_element(cx.Element{
		name:  'unsubscribe'
		attrs: [bus_attr_int('sub', sid)]
	})
	r := fab_remote_request(mut fr, verb)
	fr.mu.lock()
	fr.buf.delete(sid) // a frame routed while the verb was in flight
	still_open := fr.open
	fr.mu.unlock()
	if is_err_value(r) && !still_open {
		// the connection dropped under the verb (the daemon died before this
		// handle noticed): the daemon released every subscription of the
		// connection when it went, so there is nothing left to release — the
		// close answers null, as it does on a handle already known gone
		// (the XAP2b reader's C4, RULED: STREAM-1).
		return bus_null()
	}
	return r
}

// fab_remote_err_text spells an [err] value as one line, code first — the
// form a close's error carries when the release failed.
fn fab_remote_err_text(r cx.Node) string {
	if !r.is_element() {
		return 'E_FABRIC_REMOTE: release failed'
	}
	return '${el_attr_str(r.element(), 'code')}: ${el_attr_str(r.element(), 'message')}'
}

fn fab_remote_emit(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: emit expects ($fabric, $channel, $value)')
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	verb := cx.mk_element(cx.Element{
		name:  'emit'
		attrs: [bus_attr('channel', channel)]
		items: [
			cx.mk_element(cx.Element{
				name:  'value'
				items: [args[2]]
			}),
		]
	})
	return fab_remote_request(mut fr, verb)
}

fn fab_remote_read(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: read expects ($fabric, $channel)')
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	verb := cx.mk_element(cx.Element{
		name:  'read'
		attrs: [bus_attr('channel', channel)]
	})
	return fab_remote_request(mut fr, verb)
}

fn fab_remote_close(mut fr FabricRemote) cx.Node {
	fab_remote_teardown(mut fr, false)
	fr.mu.lock()
	fr.buf = map[int][]cx.Node{}
	fr.responders = map[string]cx.Node{}
	fr.req_buf = []cx.Element{}
	fr.want = map[i64]bool{}
	fr.replies = map[i64]cx.Element{}
	fr.upcasts = map[int]cx.Node{}
	fr.sub_windows = map[int]int{}
	fr.mu.unlock()
	// cx-platform-fabric#21: the socket's buffers go with the connection, and
	// the handle leaves the live registry; its id stays resolvable (closed)
	fr.rmu.lock()
	fr.wmu.lock()
	if !isnil(fr.net) {
		fr.net.rbuf = []u8{}
	}
	fr.wmu.unlock()
	fr.rmu.unlock()
	mut reg := fabric_reg()
	reg.rmu.lock()
	if fr.handle in reg.remotes {
		reg.remotes.delete(fr.handle)
		reg.closed[fr.handle] = &FabClosedRemote{
			handle:         fr.handle
			url:            fr.url
			tenant:         fr.tenant
			principal:      fr.principal
			responder:      fr.responder
			features:       fr.features
			pending_window: fr.pending_window
			max_frame:      fr.max_frame
		}
	}
	reg.rmu.unlock()
	return bus_null()
}

// ── §12.1 request-reply (remote tier) ─────────────────────────────────────

// fab_remote_respond registers this client as the channel's responder: the
// registration crosses the wire (the daemon enforces grants + exclusivity),
// the callable stays HERE — applied by the serve pump. The callable is held
// BEFORE the registration leaves, so a serve pump already running on the
// handle (#1771: it holds no lock) never meets a request for the channel
// without it; a refused registration puts back what was held before.
fn fab_remote_respond(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: respond expects ($fabric, $channel, $fn)')
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	if !is_fn_value(args[2]) {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: responder must be a callable (an arity-1 fn over the request value)')
	}
	verb := cx.mk_element(cx.Element{
		name:  'respond'
		attrs: [bus_attr('channel', channel)]
	})
	fr.mu.lock()
	prior := fr.responders[channel] or { bus_null() }
	had_prior := channel in fr.responders
	fr.responders[channel] = args[2]
	fr.mu.unlock()
	r := fab_remote_request(mut fr, verb)
	if r.is_element() && !is_err_value(r) && r.element().name == 'fabric-responder' {
		mut out_attrs := [bus_attr_int('handle', fr.handle)]
		out_attrs << r.element().attrs
		return cx.mk_element(cx.Element{
			name:  'fabric-responder'
			attrs: out_attrs
		})
	}
	fr.mu.lock()
	if had_prior {
		fr.responders[channel] = prior
	} else {
		fr.responders.delete(channel)
	}
	fr.mu.unlock()
	return r
}

// fab_remote_request_call is the blocking §12.1 call: one wire turn whose
// reply is the responder's answer, deadline-bounded (default 10 000 ms).
fn fab_remote_request_call(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: request expects ($fabric, $channel, $value)')
	}
	channel := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid,
			'E_FABRIC_ARG_INVALID: channel must be a non-empty string')
	}
	mut deadline_ms := i64(10000)
	if args.len > 3 {
		opts := args[3]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'deadline') {
				iv := fab_arg_int(v) or {
					return mk_err(fab_err_arg_invalid,
						'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
				}
				if iv < 0 {
					return mk_err(fab_err_arg_invalid,
						'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
				}
				deadline_ms = iv
			}
		}
	}
	verb := cx.mk_element(cx.Element{
		name:  'request'
		attrs: [bus_attr('channel', channel)]
		items: [
			cx.mk_element(cx.Element{
				name:  'value'
				items: [args[2]]
			}),
		]
	})
	return fab_remote_request_deadline(mut fr, verb, deadline_ms)
}

// fab_remote_answer_one applies the registered callable to one pushed
// request frame and sends the reply/error frame back (stream-id = the
// server's correlation id). A raised or returned err value travels as an
// `error` frame — the requester receives it verbatim. The callable runs with
// NO lock held (#1771): it may publish, request or receive on this very
// handle, and a publisher beside it never waits for it (§19 item 2).
fn fab_remote_answer_one(mut fr FabricRemote, fe cx.Element, mut env MatchEnv) {
	corr := el_attr_str(fe, 'stream').i64()
	req := fab_remote_parse_payload(fe)
	mut channel := ''
	mut value := bus_null()
	if req.is_element() {
		if req.element().name == 'fabric-request' {
			channel = req.element().attr('channel')
			for it in req.element().items {
				if it.is_element() && it.element().name == 'value' && it.element().items.len > 0 {
					value = it.element().items[0]
				}
			}
		}
	}
	fr.mu.lock()
	has := channel in fr.responders
	fv := fr.responders[channel] or { bus_null() }
	fr.mu.unlock()
	if !has {
		b := xsp_text_frame_bytes('error', corr, mk_err(fab_err_no_responder,
			'E_FABRIC_NO_RESPONDER: no callable registered for channel "${channel}" on this client')) or {
			return
		}
		if !fab_remote_write(mut fr, b, false) {
			fab_remote_teardown(mut fr, false)
		}
		return
	}
	result := apply_fn_value(fv, [value], mut env) or { bus_err_value_of(err) }
	ftype := if is_err_value(result) { 'error' } else { 'reply' }
	b := xsp_text_frame_bytes(ftype, corr, result) or { return }
	if !fab_remote_write(mut fr, b, false) {
		fab_remote_teardown(mut fr, false)
	}
}

// fab_remote_serve is the responder's pump (§12.1/§19.1 — pull stays the
// primitive): answer the buffered request frames, then run the frame router
// until the deadline/max, answering each request it routes. Returns the
// count of calls answered. The pump holds no lock while it answers (#1771),
// and its wait is bounded by its own deadline, never another pull's.
fn fab_remote_serve(mut fr FabricRemote, args []cx.Node, mut env MatchEnv) cx.Node {
	mut max := i64(-1)
	mut deadline_ms := i64(0)
	if args.len > 1 {
		opts := args[1]
		if _ := bus_map_entries(opts) {
			if v := bus_map_value(opts, 'max') {
				iv := fab_arg_int(v) or {
					return mk_err(fab_err_arg_invalid,
						'E_FABRIC_ARG_INVALID: max must be a positive int')
				}
				if iv < 1 {
					return mk_err(fab_err_arg_invalid,
						'E_FABRIC_ARG_INVALID: max must be a positive int')
				}
				max = iv
			}
			if v := bus_map_value(opts, 'deadline') {
				iv := fab_arg_int(v) or {
					return mk_err(fab_err_arg_invalid,
						'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
				}
				if iv < 0 {
					return mk_err(fab_err_arg_invalid,
						'E_FABRIC_ARG_INVALID: deadline must be ≥ 0 (ms)')
				}
				deadline_ms = iv
			}
		}
	}
	until := time.utc().unix_milli() + deadline_ms
	if !fab_remote_is_open(mut fr) {
		return mk_err(fab_err_handle, 'E_FABRIC_HANDLE: operation on a closed fabric')
	}
	mut served := i64(0)
	for max < 0 || served < max {
		fr.mu.lock()
		open := fr.open
		mut fe := cx.Element{}
		mut have := false
		if open && fr.req_buf.len > 0 {
			fe = fr.req_buf[0]
			fr.req_buf = fr.req_buf[1..].clone()
			have = true
		}
		fr.mu.unlock()
		if have {
			fab_remote_answer_one(mut fr, fe, mut env)
			served++
			continue
		}
		if !open || time.utc().unix_milli() >= until {
			break
		}
		if fab_remote_tick(mut fr, until, false, 0) == .closed {
			break
		}
	}
	return bus_int(served)
}

// ── dispatch routing ──────────────────────────────────────────────────────

// fab_remote_arg_id extracts the handle id of a [fabric]/[fabric-sub]/
// [fabric-responder] first argument IF it names a remote handle.
fn fab_remote_arg_id(args []cx.Node) ?int {
	if args.len < 1 {
		return none
	}
	id := fab_handle_of(args[0], 'fabric') or {
		fab_handle_of(args[0], 'fabric-sub') or {
			fab_handle_of(args[0], 'fabric-responder') or { return none }
		}
	}
	fab_remote_lookup(id) or { return none }
	return id
}

// fabric_remote_builtin routes a fabric verb whose first argument is a
// REMOTE handle; returns none for embedded handles (the caller falls
// through to the embedded implementations).
fn fabric_remote_builtin(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('fabric-') {
		return none
	}
	id := fab_remote_arg_id(args) or { return none }
	mut fr := fab_remote_lookup(id) or { return none }
	match name {
		'fabric-publish' {
			return fab_remote_publish(mut fr, args)
		}
		'fabric-declare' {
			return fab_remote_declare(mut fr, args)
		}
		'fabric-declared' {
			return fab_remote_declared(mut fr, args)
		}
		'fabric-subscribe' {
			return fab_remote_subscribe(mut fr, args, false)
		}
		'fabric-observe' {
			return fab_remote_subscribe(mut fr, args, true)
		}
		'fabric-receive' {
			return fab_remote_receive(mut fr, args)
		}
		'fabric-ack' {
			return fab_remote_ack(mut fr, args)
		}
		'fabric-emit' {
			return fab_remote_emit(mut fr, args)
		}
		'fabric-read' {
			return fab_remote_read(mut fr, args)
		}
		'fabric-respond' {
			return fab_remote_respond(mut fr, args)
		}
		'fabric-close' {
			return fab_remote_close(mut fr)
		}
		else {
			return none
		}
	}
}

// fabric_remote_builtin_env routes the env-aware verbs whose first argument
// is a remote handle — `request` (a wire turn; env unused but the chain is
// one) and `serve` (applies the client-held responder callable).
fn fabric_remote_builtin_env(name string, args []cx.Node, mut env MatchEnv) ?cx.Node {
	if !name.starts_with('fabric-') {
		return none
	}
	id := fab_remote_arg_id(args) or { return none }
	mut fr := fab_remote_lookup(id) or { return none }
	match name {
		'fabric-request' {
			return fab_remote_request_call(mut fr, args)
		}
		'fabric-serve' {
			return fab_remote_serve(mut fr, args, mut env)
		}
		else {
			return none
		}
	}
}

// ── §9.3 the declared schema over the wire ─────────────────────────────────────────────────────
//
// [declare stream=… [schema TEXT-OR-ELEMENT] [claim [schema-lineage …]]?] and [declared stream=…]:
// the daemon runs the embedded verbs on its mount under the session principal (a declare is a
// publish on the stream; declared needs observe).

fn fab_remote_declare(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 3 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declare expects ($fabric, $stream, $schema, $opts?)')
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	mut items := [
		cx.mk_element(cx.Element{
			name:  'schema'
			items: [args[2]]
		}),
	]
	if args.len > 3 {
		if c := bus_map_value(args[3], 'claim') {
			items << cx.mk_element(cx.Element{
				name:  'claim'
				items: [c]
			})
		}
	}
	return fab_remote_request(mut fr, cx.mk_element(cx.Element{
		name:  'declare'
		attrs: [bus_attr('stream', stream)]
		items: items
	}))
}

fn fab_remote_declared(mut fr FabricRemote, args []cx.Node) cx.Node {
	if args.len < 2 {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: declared expects ($fabric, $stream)')
	}
	stream := fab_arg_string(args[1]) or {
		return mk_err(fab_err_arg_invalid, 'E_FABRIC_ARG_INVALID: stream must be a non-empty string')
	}
	return fab_remote_request(mut fr, cx.mk_element(cx.Element{
		name:  'declared'
		attrs: [bus_attr('stream', stream)]
	}))
}

// fab_remote_upcast applies a remote subscription's chain to the entries a receive drained: the
// upcast entries, or — at the first entry the chain refuses — the entries before it, the refused
// entry and the rest put back at the head of the buffer, so the next receive meets the refusal
// (CXER4641) first and the entry stays the head of the uncommitted tail.
fn fab_remote_upcast(mut fr FabricRemote, sid int, entries []cx.Node, mut env MatchEnv) ([]cx.Node, cx.Node, bool) {
	fr.mu.lock()
	chain := fr.upcasts[sid] or {
		fr.mu.unlock()
		return entries, cx.mk_null(), true
	}
	fr.mu.unlock()
	mut out := []cx.Node{cap: entries.len}
	for i, e in entries {
		u := fab_upcast_entry(e, chain, mut env)
		if is_err_value(u) {
			fr.mu.lock()
			mut rest := entries[i..].clone()
			rest << fr.buf[sid] or { []cx.Node{} }
			fr.buf[sid] = rest
			fr.mu.unlock()
			if out.len == 0 {
				return out, u, false
			}
			return out, cx.mk_null(), true
		}
		out << u
	}
	return out, cx.mk_null(), true
}
