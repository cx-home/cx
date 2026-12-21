@[has_globals]
module cxnet

import net
import net.mbedtls
import os
import sync
import time

// http_h2_serve.v — TLS + HTTP/2 on the [?http-service] / [$http:serve]
// serve path (#875; spec/03-approved/platform/http.md §13, ruling H2-1).
//
// With a `[tls cert=PATH key=PATH]` child present the listener terminates
// TLS (mbedtls, the net-layer stack) and offers ALPN ("h2", "http/1.1");
// the negotiated protocol selects the connection's framing:
//
//   - "h2"        → the RFC-7540 connection driver below. TRANSPORT-ONLY
//                   REUSE of the #105 codec that shipped for the store's
//                   gRPC edge (store_grpc_h2.v frame layer + the HPACK
//                   coder) — no gRPC semantics exist anywhere on this path
//                   (gRPC stays an external-adapter surface, owner doctrine
//                   2026-08-20). Each h2 stream materializes exactly one
//                   exchange dispatched through the SAME transport-neutral
//                   dispatch_request the picoev lane uses; handlers run on
//                   the SHARED bounded executor pool (http.md §14 — the
//                   connection's I/O thread never evaluates CX), and a full
//                   ring sheds an inline 503 HEADERS, no evaluation.
//   - "http/1.1"  → the existing h1 semantics over the TLS transport:
//     (or none)     requests parse to the same shapes, dispatch through the
//                   same dispatch_request, and responses serialize through
//                   the SAME serialize_wire — byte-identical to the
//                   cleartext path by construction.
//
// There is NO h2c: cleartext stays HTTP/1.1 only (browsers do not speak
// cleartext h2 — §13.1). An h2 preface on a cleartext or ALPN-http/1.1
// connection is answered as a malformed h1 request, never as h2.
//
// SSE over h2 (§13.3): a handler's `[sse-subscribe topic=…]` promotion
// lowers to a held-open stream whose event writes are DATA frames under
// PER-STREAM flow control (WINDOW_UPDATE): a slow consumer's frames queue
// against its own stream window and a bounded per-stream buffer — never
// against the connection or a sibling stream. Buffer overflow terminates
// exactly that stream (RST_STREAM ENHANCE_YOUR_CALM); siblings continue.
// This replaces §3.6's OS-write-blocking backpressure rule for h2 streams.
//
// Threading model: mbedtls does not permit concurrent operations on one
// ssl context, so ALL socket I/O for a connection happens on its OWNER
// thread (the per-connection loop): executors and SSE publishers only
// ENQUEUE frames under the connection mutex (bounded, never blocking on
// I/O), and the owner loop alternates a short-timeout read with a drain
// of the writable frames. The h2 protocol-error discipline mirrors the
// hardened gRPC lane (#222/#223): exact preface, oversized-frame refusal,
// header-block caps, GOAWAY on connection errors. Protocol errors stay
// wire-level (GOAWAY/RST error codes); no CX-level error value surfaces
// from them, so no new CXER is minted (§13.2's band stays unallocated
// until a CX-visible surface needs one).

// ── tuning constants ─────────────────────────────────────────────────────────

// h2s_tick — the owner loop's read timeout: the upper bound on how long a
// queued outbound frame waits for the wire (mean ~half). Small enough for
// live-feed latency, large enough that an idle connection costs ~200
// syscalls/s. (A wakeable writer would need concurrent mbedtls access —
// unsafe on one ssl context; this is the v1 pacing.)
const h2s_tick = 5 * time.millisecond

// h2s_stream_pend_cap bounds one stream's outbound queue (a slow SSE
// consumer). Overflow resets that stream only (§13.3).
const h2s_stream_pend_cap = 1 << 20 // 1 MiB

// h2s_body_cap bounds one stream's accumulated inbound DATA (request body).
const h2s_body_cap = 10 << 20 // 10 MiB — mirrors the default max-body-bytes

// h2s_recv_window_grant — the connection-level receive window the server
// grants up front (mirrors the gRPC lane's conservative floor); per-stream
// inbound credit is re-granted 1:1 as DATA is consumed.
const h2s_recv_window_grant = u32(1) << 20

// h2s_max_streams — SETTINGS_MAX_CONCURRENT_STREAMS this server advertises and
// enforces (RFC 9113 §5.1.2): open + half-closed streams, held SSE feeds
// included; a HEADERS past it is refused (RST_STREAM REFUSED_STREAM, safe to
// retry). 256 holds a browser's tabs' feeds on one connection with room for
// their requests (cx-platform-xap#20 holds fifty feeds on one).
const h2s_max_streams = u32(256)

// h2s_ended_cap bounds the per-connection memory of closed stream ids (so a
// late frame on one gets the RFC's answer, not "idle"); older ids fall back
// to the implicitly-closed reading.
const h2s_ended_cap = 4096

// the RFC 9113 §7 codes this lane answers with beyond the codec's set
const h2s_err_stream_closed = u32(0x5)
const h2s_err_refused_stream = u32(0x7)

// frame types the frame codec does not name
const h2s_priority = u8(0x2)
const h2s_push_promise = u8(0x5)

// h2s_window_max — the largest legal flow-control window (2^31-1, §6.9.1)
const h2s_window_max = i64(0x7fffffff)

// h1s_idle_timeout — how long a kept-alive TLS h1 connection may sit idle
// between requests before the owner thread closes it.
const h1s_idle_timeout = 30 * time.second

// ── connection cap ────────────────────────────────────────────────────────────
// TLS connections are thread-per-connection (h2 multiplexes all of one
// client's tabs onto one connection, so connections ≈ clients). The cap
// refuses accepts beyond it — bounded by construction, never unbounded
// thread growth. CX_HTTP_TLS_CONNS overrides (deploy-time ops config).
__global (
	cx_tls_conn_count u32
	cx_tls_conn_cap   u32
)

// ── SSE subscriber registries (TLS transports) ───────────────────────────────
// The picoev lane's registry (cx_sse_topic_subs) is raw-fd keyed; TLS
// transports cannot take raw fd writes, so they register here instead and
// cx_sse_topic_publish fans out to both. Same atomicity contract: the
// initial ack is enqueued under the registry lock, so a concurrent publish
// either misses the not-yet-acked subscriber or follows its ack in order.
struct H2TopicSub {
mut:
	conn   &H2ServeConn = unsafe { nil }
	stream u32
}

@[heap]
struct TlsSseSink {
mut:
	mu     &sync.Mutex = unsafe { nil }
	q      [][]u8
	bytes  int
	closed bool
}

__global (
	cx_sse_h2_lock   &sync.Mutex
	cx_sse_h2_subs   map[string][]H2TopicSub
	cx_sse_tls1_lock &sync.Mutex
	cx_sse_tls1_subs map[string][]&TlsSseSink
)

// http_tls_serve_init_globals — called from services_listener_init_globals
// (module init, before any thread): reference-typed mutexes + explicit
// empty-map inits, per the Darwin value-mutex trap (#275/#303).
fn http_tls_serve_init_globals() {
	cx_sse_h2_lock = sync.new_mutex()
	cx_sse_h2_subs = map[string][]H2TopicSub{}
	cx_sse_tls1_lock = sync.new_mutex()
	cx_sse_tls1_subs = map[string][]&TlsSseSink{}
	sse_vsink_init_globals()
	cx_tls_conn_count = 0
	cx_tls_conn_cap = 256
	if ov := os.getenv_opt('CX_HTTP_TLS_CONNS') {
		k := ov.int()
		if k >= 1 {
			cx_tls_conn_cap = u32(k)
		}
	}
}

// ── the TLS listener ─────────────────────────────────────────────────────────

// start_tls_service_listener binds host:port as a TLS listener offering
// ALPN ("h2", "http/1.1") and spawns the accept loop. Used by BOTH serve
// surfaces (§13.1): [?http-service] with a [tls] child (mode .service) and
// [$http:serve "tls://…" $handler {tls: {…}}] (mode .handler).
fn start_tls_service_listener(mut h ListenerHandler, host string, port int, cert string, key string) ! {
	serve_file_cache_init()
	cx_dispatch_start_executors() // idempotent; h2 jobs ride the shared pool
	if tls_reactor_enabled() {
		// TLS on the picoev reactors (the default; CX_TLS_REACTOR=0 keeps
		// the thread path below), no thread per
		// HTTP/1.1 connection; an h2 connection is handed to its own thread
		// after the handshake (tls_reactor_notd_wasm32_emcc.c.v, slice B)
		spawn_reactors(mut h, host, port, TlsReactorSpec{
			cert: cert
			key:  key
			alpn: 'h2,http/1.1'
		}) or { return error('tls listen ${host}:${port}: ${err.msg()}') }
		return
	}
	bind_host := if host == '' { listener_default_host } else { host }
	// read_timeout here IS the accepted connections' C-level read timeout
	// (mbedtls applies the LISTENER conf to every accepted conn; a per-conn
	// set_read_timeout writes an unused conf) — it becomes the owner loops'
	// tick. The handshake is immune: tls_accept_loop drives it through the
	// NONBLOCKING bio (accept_raw + complete_handshake) with its own budget.
	cfg := mbedtls.SSLConnectConfig{
		cert:           cert
		cert_key:       key
		validate:       false
		alpn_protocols: ['h2', 'http/1.1']
		read_timeout:   h2s_tick
	}
	mut l := mbedtls.new_ssl_listener('${bind_host}:${port}', cfg) or {
		return error('tls listen ${bind_host}:${port}: ${err.msg()}')
	}
	spawn tls_accept_loop(mut l, h)
}

// start_tls_listener — the TLS + ALPN path for a listener another product
// built (cx-platform-xap#20: `[$xap:serve]`'s tls: option, mode .xap).
pub fn start_tls_listener(mut h ListenerHandler, host string, port int, cert string, key string) ! {
	start_tls_service_listener(mut h, host, port, cert, key)!
}

fn tls_accept_loop(mut l mbedtls.SSLListener, h &ListenerHandler) {
	for {
		// accept the TCP connection (1s poll, retried forever) and hand it to
		// its own thread at once: the TLS handshake (an ECDHE + signature, a
		// few ms of CPU and one or two round trips) runs THERE, over the
		// nonblocking bio with a real budget — the 5ms conf read-tick must
		// never bound a handshake round trip. Handshaking here serialized
		// every connection behind the one before it, and the listen queue
		// (mbedtls' backlog of 10) overflowed under a burst of new clients:
		// 128 clients connecting at once saw connect() time out
		// (cx-platform-net#17). The RNG the handshakes share is locked
		// (tls_listener_rng), so concurrent handshakes are safe.
		mut conn := l.accept_raw_with_timeout(1 * time.second) or { continue }
		if C.atomic_load_u32(&cx_tls_conn_count) >= cx_tls_conn_cap {
			// over the connection cap: refuse loudly (close) before spending
			// a handshake on it, never queue.
			conn.shutdown() or {}
			continue
		}
		C.atomic_fetch_add_u32(&cx_tls_conn_count, 1)
		spawn tls_conn_thread(mut conn, h)
	}
}

fn tls_conn_thread(mut conn mbedtls.SSLConn, h &ListenerHandler) {
	defer {
		C.atomic_fetch_sub_u32(&cx_tls_conn_count, 1)
	}
	conn.complete_handshake(10 * time.second) or {
		conn.shutdown() or {}
		return
	}
	alpn := conn.negotiated_alpn()
	peer := listener_peer(conn.server_fd.fd)
	if alpn == 'h2' {
		mut w := H2Wire{
			ssl: unsafe { &mbedtls.SSLConn(conn) }
		}
		h2s_serve_conn(mut w, h, peer)
	} else {
		// "http/1.1" or no ALPN offered → the existing h1 path over TLS (§13.1).
		h1s_serve_conn(mut conn, h, peer)
	}
}

// tls_err_is_timeout — a short-timeout read tick (owner-loop pacing), as
// distinct from a fatal read error / EOF.
fn tls_err_is_timeout(e IError) bool {
	if e.code() == net.err_timed_out_code {
		return true
	}
	if e.code() == -26624 { // MBEDTLS_ERR_SSL_TIMEOUT (-0x6800)
		return true
	}
	m := e.msg()
	return m.contains('timed out') || m.contains('did not receive any data')
}

// ── HTTP/1.1 over TLS ────────────────────────────────────────────────────────
//
// The same request shapes, the same dispatch_request, the same
// serialize_wire — byte-identical responses to the cleartext lane. One
// connection serves one request at a time (h1 semantics), on its own
// thread: a blocking handler parks exactly this connection, nothing else.

struct TlsLineReader {
mut:
	conn &mbedtls.SSLConn = unsafe { nil }
	buf  []u8
	pos  int
}

// fill reads more bytes, riding out the listener-conf read ticks (the 5ms
// pacing every accepted conn inherits) until `deadline`. Returns false on
// EOF / fatal error / the deadline elapsing with nothing received.
fn (mut r TlsLineReader) fill(deadline time.Time) bool {
	mut tmp := []u8{len: 8192}
	for {
		n := r.conn.read(mut tmp) or {
			if tls_err_is_timeout(err) {
				if time.now() < deadline {
					continue
				}
				return false
			}
			return false
		}
		if n <= 0 {
			return false
		}
		r.buf << tmp[..n]
		return true
	}
	return false
}

// read_line returns one \r\n- (or \n-) terminated line, without the
// terminator. none on EOF or on `deadline` before a full line arrives.
fn (mut r TlsLineReader) read_line(deadline time.Time) ?string {
	for {
		for i := r.pos; i < r.buf.len; i++ {
			if r.buf[i] == `\n` {
				mut end := i
				if end > r.pos && r.buf[end - 1] == `\r` {
					end--
				}
				line := r.buf[r.pos..end].bytestr()
				r.pos = i + 1
				r.compact()
				return line
			}
		}
		if !r.fill(deadline) {
			return none
		}
	}
	return none
}

fn (mut r TlsLineReader) read_exact(n int, deadline time.Time) ?[]u8 {
	for r.buf.len - r.pos < n {
		if !r.fill(deadline) {
			return none
		}
	}
	out := r.buf[r.pos..r.pos + n].clone()
	r.pos += n
	r.compact()
	return out
}

fn (mut r TlsLineReader) compact() {
	if r.pos > 0 {
		r.buf = r.buf[r.pos..].clone()
		r.pos = 0
	}
}

fn h1s_serve_conn(mut conn mbedtls.SSLConn, hl &ListenerHandler, peer string) {
	mut h := unsafe { &ListenerHandler(hl) }
	mut r := TlsLineReader{
		conn: unsafe { &mbedtls.SSLConn(conn) }
	}
	for {
		// idle budget: a kept-alive connection may sit quiet this long
		// between requests; once a request starts, the same deadline bounds
		// its head+body arrival.
		deadline := time.now().add(h1s_idle_timeout)
		req_line := r.read_line(deadline) or { break } // EOF or idle timeout — close
		if req_line.trim_space() == '' {
			continue // tolerate a bare CRLF between pipelined requests
		}
		parts := req_line.split(' ')
		if parts.len < 3 {
			break // malformed request line — close (mirrors the parser lane)
		}
		method := parts[0].to_upper()
		target := parts[1]
		mut hdrs := []WireHeader{}
		mut xsp := XspReqHdrs{}
		mut clen := 0
		mut header_ok := true
		for {
			line := r.read_line(deadline) or {
				header_ok = false
				break
			}
			if line == '' {
				break
			}
			ci := line.index(':') or { continue }
			hname := line[..ci].trim_space()
			hval := line[ci + 1..].trim_space()
			lname := hname.to_lower()
			if lname == 'content-length' {
				clen = hval.int()
			} else if lname == 'xsp-channel' {
				xsp.channel = hval
			} else if lname == 'xsp-counter' {
				xsp.counter = hval
			} else if lname == 'xsp-proof' {
				xsp.proof = hval
			}
			hdrs << WireHeader{
				name:  hname
				value: hval
			}
		}
		if !header_ok {
			break
		}
		mut body := ''
		if clen > 0 {
			bb := r.read_exact(clen, deadline) or { break }
			body = bb.bytestr()
		}
		w := dispatch_request(mut h, method, target, body, xsp, hdrs, peer)
		if w.sse {
			if w.sse_topic == '' {
				// the application host's feed (cx-platform-xap#20): a sink
				// under a virtual descriptor, handed to the host where the
				// cleartext listener hands it the fd; this thread drains it.
				mut xsink := &TlsSseSink{
					mu: sync.new_mutex()
				}
				vid := sse_vsink_register(&SseVSink{
					tls: xsink
				})
				cx_xap_sse_subscribe_hook(w.sse_rt, vid, 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n' +
					w.body, w.sse_delta, w.sse_seq, w.sse_xsp)
				h1s_sse_pump(mut conn, mut xsink)
				sse_vsink_drop(vid)
				break
			}
			prelude := 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: keep-alive\r\n\r\n' +
				w.body
			mut sink := &TlsSseSink{
				mu: sync.new_mutex()
			}
			// SSE-1: an XSP-envelope subscription registers under the topic's
			// envelope sibling key — same topic, negotiated carriage.
			cx_sse_tls1_subscribe(sse_topic_key(w.sse_topic, w.sse_xsp), mut sink,
				prelude)
			h1s_sse_pump(mut conn, mut sink)
			cx_sse_tls1_drop_sink(sink)
			break
		}
		out := serialize_wire(w, method == 'HEAD')
		conn.write(out.bytes()) or { break }
		// keep-alive: loop for the next request on this connection (h1.1
		// default — serialize_wire sets no Connection header, same as the
		// cleartext lane).
	}
	conn.shutdown() or {}
}

// h1s_sse_pump — the owner loop for a TLS h1 connection promoted to an SSE
// feed: drain the sink's queued frames to the wire, tick-read to detect the
// peer closing. All ssl I/O stays on this thread.
fn h1s_sse_pump(mut conn mbedtls.SSLConn, mut sink TlsSseSink) {
	// the listener-conf read timeout (h2s_tick) paces this loop
	mut tmp := []u8{len: 512}
	for {
		sink.mu.lock()
		mut batch := []u8{}
		for b in sink.q {
			batch << b
		}
		sink.q = [][]u8{}
		sink.bytes = 0
		closed := sink.closed
		sink.mu.unlock()
		if batch.len > 0 {
			conn.write(batch) or { break }
		}
		if closed {
			break
		}
		n := conn.read(mut tmp) or {
			if tls_err_is_timeout(err) {
				continue
			}
			break
		}
		if n <= 0 {
			break // peer closed the feed
		}
		// bytes from an SSE client are ignored (h1 half-close semantics)
	}
	sink.mu.lock()
	sink.closed = true
	sink.mu.unlock()
}

// cx_sse_tls1_subscribe enqueues the ack (prelude + optional initial frame)
// and registers the sink — atomically under the registry lock, mirroring
// the fd lane's readiness-barrier contract.
fn cx_sse_tls1_subscribe(topic string, mut sink TlsSseSink, ack string) {
	cx_sse_tls1_lock.lock()
	sink.mu.lock()
	sink.q << ack.bytes()
	sink.bytes += ack.len
	sink.mu.unlock()
	// -prod checker: a map value holding pointers reads through `or {}`.
	mut subs := cx_sse_tls1_subs[topic] or { []&TlsSseSink{} }
	subs << sink
	cx_sse_tls1_subs[topic] = subs
	cx_sse_tls1_lock.unlock()
}

// cx_sse_tls1_drop_sink removes a closed sink from every topic.
fn cx_sse_tls1_drop_sink(sink &TlsSseSink) {
	cx_sse_tls1_lock.lock()
	for topic, sinks in cx_sse_tls1_subs {
		mut kept := []&TlsSseSink{}
		for s in sinks {
			if s != sink {
				kept << s
			}
		}
		cx_sse_tls1_subs[topic] = kept
	}
	cx_sse_tls1_lock.unlock()
}

// cx_sse_tls1_topic_publish enqueues one frame to every TLS-h1 subscriber
// of `topic`; returns the number accepted. Pure memcpy under the sink lock
// — a publisher never blocks on any connection's I/O.
fn cx_sse_tls1_topic_publish(topic string, frame string) int {
	cx_sse_tls1_lock.lock()
	sinks := (cx_sse_tls1_subs[topic] or { []&TlsSseSink{} }).clone()
	cx_sse_tls1_lock.unlock()
	mut delivered := 0
	mut dead := []&TlsSseSink{}
	for s in sinks {
		mut sink := unsafe { &TlsSseSink(s) }
		sink.mu.lock()
		if sink.closed || sink.bytes + frame.len > h2s_stream_pend_cap {
			// closed, or a slow consumer over the buffer bound: drop the feed
			// (the owner loop observes `closed` and tears the connection down).
			sink.closed = true
			sink.mu.unlock()
			dead << s
			continue
		}
		sink.q << frame.bytes()
		sink.bytes += frame.len
		sink.mu.unlock()
		delivered++
	}
	for s in dead {
		cx_sse_tls1_drop_sink(s)
	}
	return delivered
}

// ── HTTP/2 server connection ─────────────────────────────────────────────────

// H2SrvStream accumulates one inbound stream's header block + DATA until it
// half-closes (mirrors the gRPC lane's assembly, minus the gRPC message
// framing — the DATA bytes ARE the request body here).
@[heap]
struct H2SrvStream {
mut:
	headers      map[string]string
	data         []u8
	stream_done  bool
	dispatched   bool
	clen         i64 = -1 // the request's content-length, -1 = none (§8.1.1)
	recv_window  i64 = 65535 // what the client may still send on it (SETTINGS default)
}

// H2SendQ is one stream's outbound DATA queue + send-side flow-control
// window (client-controlled via SETTINGS_INITIAL_WINDOW_SIZE and
// WINDOW_UPDATE).
@[heap]
struct H2SendQ {
mut:
	window    i64
	chunks    [][]u8
	off       int // read offset into chunks[0] (partial frame under a tight window)
	bytes     int
	end_after bool // emit END_STREAM once the queue drains (response bodies)
	dead      bool // stream reset (overflow / client RST) — drop writes
}

// H2ServeConn is one h2 connection's server state. The owner thread (the
// per-connection loop) is the ONLY thread that touches `ssl` and the
// inbound-assembly fields; `mu` guards everything executors and publishers
// reach (outq / pend / windows / sse_streams / closed).
@[heap]
pub struct H2ServeConn {
mut:
	ssl     &mbedtls.SSLConn = unsafe { nil }
	handler &ListenerHandler = unsafe { nil }
	mu      &sync.Mutex      = unsafe { nil }
	// inbound (owner thread only)
	dec          HpackDecoder
	streams      map[u32]&H2SrvStream // open streams still receiving
	preface_seen bool
	got_settings bool // the client's preface SETTINGS (its first frame, §3.4)
	max_stream   u32  // the highest client stream id opened
	fatal        bool
	recv_conn    i64 = 65535 + i64(h2s_recv_window_grant) // connection receive window
	recv_unacked i64 // consumed connection credit not yet returned (WINDOW_UPDATE batching)
	// the header block in progress (RFC 9113 §4.3: one at a time per
	// connection; any other frame before its END_HEADERS is a PROTOCOL_ERROR)
	hb_sid   u32
	hb_buf   []u8
	hb_es    bool // the HEADERS frame carried END_STREAM
	hb_conts int
	hb_err   u32  // a stream error found in the HEADERS frame itself (self-dependency)
	hb_new   bool // the HEADERS opened its stream (an id above every earlier one)
	// closed stream ids: 1 = the client ended it (END_STREAM), 2 = the client
	// reset it, 3 = this server reset it (later frames on it are ignored, §5.1)
	ended   map[u32]u8
	ended_q []u32
	// outbound (shared, under mu)
	outq        [][]u8
	pend        map[u32]&H2SendQ
	conn_window i64 = 65535
	init_window i64 = 65535
	max_frame   int = 16384
	sse_streams map[u32]string
	// live: the streams this connection counts against
	// SETTINGS_MAX_CONCURRENT_STREAMS — opened by a HEADERS, gone when the
	// response's END_STREAM is written or the stream is reset. A response
	// for a stream no longer live is dropped (never DATA on a closed stream).
	live map[u32]bool
	// the owner loop's wake-up (h2_wake_notd_wasm32_emcc.c.v): a frame queued
	// by another thread while the owner sleeps in poll() writes one byte to
	// the pipe; wake_armed says one is already pending this round
	wake       H2Wake
	wake_armed bool
	owner      usize // the owner thread (its own queued frames need no wake)
	// cx-platform-xap#20: the virtual descriptors of the application host's
	// feeds on this connection, dropped when it closes
	vsinks []int
	closed bool
	peer   string // the client's address (cx-platform-xap#22), read once at accept
}

// ctl enqueues one non-flow-controlled frame (SETTINGS/ACK/PING-ACK/
// WINDOW_UPDATE/RST/GOAWAY/response HEADERS).
fn (mut c H2ServeConn) ctl(f H2Frame) {
	c.mu.lock()
	if !c.closed {
		c.outq << h2_frame_encode(f)
		c.wake_locked()
	}
	c.mu.unlock()
}

// wake_locked tells a sleeping owner loop there is output (caller holds mu).
fn (mut c H2ServeConn) wake_locked() {
	if c.closed || c.wake_armed || usize(C.pthread_self()) == c.owner {
		return
	}
	c.wake_armed = true
	c.wake.signal()
}

// sendq returns (creating lazily) the stream's outbound queue. Caller holds mu.
fn (mut c H2ServeConn) sendq(sid u32) &H2SendQ {
	if sid in c.pend {
		return c.pend[sid] or { &H2SendQ{} }
	}
	q := &H2SendQ{
		window: c.init_window
	}
	c.pend[sid] = q
	return q
}

// enqueue_data queues DATA bytes for a stream (any thread; bounded, never
// blocks on I/O). Returns false when the connection is closed or the stream
// is dead / overflowed — the overflow resets exactly that stream (§13.3).
fn (mut c H2ServeConn) enqueue_data(sid u32, data []u8, end bool) bool {
	c.mu.lock()
	if c.closed {
		c.mu.unlock()
		return false
	}
	if sid !in c.live {
		// the stream ended or was reset: nothing more goes out on it
		c.mu.unlock()
		return false
	}
	mut q := c.sendq(sid)
	if q.dead {
		c.mu.unlock()
		return false
	}
	if q.bytes + data.len > h2s_stream_pend_cap {
		// slow consumer: terminate THIS stream only; siblings keep flowing.
		q.dead = true
		q.chunks = [][]u8{}
		q.bytes = 0
		c.outq << h2_frame_encode(h2_rst_stream(sid, h2_err_enhance_your_calm))
		c.sse_streams.delete(sid)
		c.live.delete(sid)
		c.wake_locked()
		c.mu.unlock()
		return false
	}
	if data.len == 0 {
		// an empty write queues nothing (cx-platform-xap#20): a zero-length
		// chunk at the head of the queue stops the flush (`n <= 0`) and every
		// chunk behind it waits forever — a feed subscribed with no initial
		// frame (a Last-Event-ID resume) was never pushed again. An empty END
		// with nothing pending is one zero-length DATA frame carrying it.
		if end {
			if q.chunks.len == 0 {
				c.outq << h2_frame_encode(H2Frame{
					typ:       h2_data
					flags:     h2_flag_end_stream
					stream_id: sid
				})
				c.pend.delete(sid)
				c.live.delete(sid)
			} else {
				q.end_after = true
			}
			c.wake_locked()
		}
		c.mu.unlock()
		return true
	}
	q.chunks << data
	q.bytes += data.len
	if end {
		q.end_after = true
	}
	c.wake_locked()
	c.mu.unlock()
	return true
}

// credit applies a WINDOW_UPDATE (stream 0 = connection-level); false when
// the window would pass 2^31-1 (§6.9.1: FLOW_CONTROL_ERROR). A stream no
// longer live is ignored (§6.9: a WINDOW_UPDATE may cross its close).
fn (mut c H2ServeConn) credit(sid u32, inc u32) bool {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if sid == 0 {
		if c.conn_window + i64(inc) > h2s_window_max {
			return false
		}
		c.conn_window += i64(inc)
		return true
	}
	if sid !in c.live {
		return true
	}
	mut q := c.sendq(sid)
	if q.window + i64(inc) > h2s_window_max {
		return false
	}
	q.window += i64(inc)
	return true
}

// collect_writable drains everything currently writable — control frames
// first, then per-stream DATA within min(stream window, connection window,
// max frame size). Called by the owner thread only.
fn (mut c H2ServeConn) collect_writable() []u8 {
	c.mu.lock()
	mut out := []u8{}
	for b in c.outq {
		out << b
	}
	c.outq = [][]u8{}
	mut done := []u32{}
	sids := c.pend.keys()
	for sid in sids {
		mut q := c.pend[sid] or { continue }
		if q.dead {
			done << sid
			continue
		}
		for q.chunks.len > 0 && q.window > 0 && c.conn_window > 0 {
			first := q.chunks[0]
			mut n := first.len - q.off
			if i64(n) > q.window {
				n = int(q.window)
			}
			if i64(n) > c.conn_window {
				n = int(c.conn_window)
			}
			if n > c.max_frame {
				n = c.max_frame
			}
			if n <= 0 {
				break
			}
			payload := first[q.off..q.off + n].clone()
			last := q.chunks.len == 1 && q.off + n == first.len
			flags := if last && q.end_after { h2_flag_end_stream } else { u8(0) }
			out << h2_frame_encode(H2Frame{
				typ:       h2_data
				flags:     flags
				stream_id: sid
				payload:   payload
			})
			q.window -= i64(n)
			c.conn_window -= i64(n)
			q.bytes -= n
			q.off += n
			if q.off == first.len {
				q.chunks.delete(0)
				q.off = 0
			}
		}
		if q.chunks.len == 0 && q.end_after {
			done << sid
		}
	}
	for sid in done {
		c.pend.delete(sid)
		c.live.delete(sid)
	}
	c.mu.unlock()
	return out
}

// write_response emits one exchange's response: HEADERS (+ flow-controlled
// DATA). h2 forbids connection-specific headers (RFC 7540 §8.1.2.2); the
// content-length is recomputed from the body, exactly like serialize_wire.
fn (mut c H2ServeConn) write_response(sid u32, w WireResp, is_head bool) {
	mut hdrs := [HpackHeader{':status', w.status.str()}]
	for hv in w.headers {
		ln := hv.name.to_lower()
		if ln in ['connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'upgrade',
			'content-length'] {
			continue
		}
		hdrs << HpackHeader{ln, hv.value}
	}
	hdrs << HpackHeader{'content-length', w.body.len.str()}
	body_empty := is_head || w.body.len == 0
	flags := h2_flag_end_headers | if body_empty { h2_flag_end_stream } else { u8(0) }
	frame := h2_frame_encode(H2Frame{
		typ:       h2_headers
		flags:     flags
		stream_id: sid
		payload:   hpack_encode_header_list(hdrs)
	})
	c.mu.lock()
	if c.closed || sid !in c.live {
		// reset (or the connection went) while the handler ran: no frame on
		// a closed stream (§5.1)
		c.mu.unlock()
		return
	}
	c.outq << frame
	if body_empty {
		c.live.delete(sid)
	}
	c.wake_locked()
	c.mu.unlock()
	if !body_empty {
		c.enqueue_data(sid, w.body.bytes(), true)
	}
}

// begin_sse_stream promotes a stream to a held-open event feed: the SSE
// response HEADERS (no END_STREAM), then — atomically under the registry
// lock — the initial frame enqueue + the subscriber registration (the same
// readiness-barrier contract as the fd lane).
fn (mut c H2ServeConn) begin_sse_stream(sid u32, topic string, initial string) {
	// The whole promotion happens under the registry lock: the response
	// HEADERS and the initial frame are queued BEFORE the registration
	// becomes visible, so a concurrent publish either misses this stream
	// (client hasn't seen its ack) or enqueues strictly after the ack —
	// and DATA can never precede the HEADERS on the wire (outq drains
	// first within a batch, and both were queued before any publish).
	cx_sse_h2_lock.lock()
	frame := h2_frame_encode(H2Frame{
		typ:       h2_headers
		flags:     h2_flag_end_headers
		stream_id: sid
		payload:   hpack_encode_header_list([
			HpackHeader{':status', '200'},
			HpackHeader{'content-type', 'text/event-stream'},
			HpackHeader{'cache-control', 'no-cache'},
		])
	})
	c.mu.lock()
	if c.closed || sid !in c.live {
		c.mu.unlock()
		cx_sse_h2_lock.unlock()
		return
	}
	c.outq << frame
	c.wake_locked()
	c.mu.unlock()
	if initial != '' {
		c.enqueue_data(sid, initial.bytes(), false)
	}
	c.mu.lock()
	c.sse_streams[sid] = topic
	c.mu.unlock()
	// -prod checker: a map value holding pointers reads through `or {}`.
	mut subs := cx_sse_h2_subs[topic] or { []H2TopicSub{} }
	subs << H2TopicSub{
		conn:   c
		stream: sid
	}
	cx_sse_h2_subs[topic] = subs
	cx_sse_h2_lock.unlock()
}

// begin_sse_vstream promotes a stream to a held-open feed whose frames the
// application host enqueues through a virtual descriptor (cx-platform-xap#20):
// the SSE response HEADERS, no END_STREAM.
fn (mut c H2ServeConn) begin_sse_vstream(sid u32) bool {
	frame := h2_frame_encode(H2Frame{
		typ:       h2_headers
		flags:     h2_flag_end_headers
		stream_id: sid
		payload:   hpack_encode_header_list([
			HpackHeader{':status', '200'},
			HpackHeader{'content-type', 'text/event-stream'},
			HpackHeader{'cache-control', 'no-cache'},
		])
	})
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	if c.closed || sid !in c.live {
		return false
	}
	c.outq << frame
	c.sse_streams[sid] = ''
	c.wake_locked()
	return true
}

// cx_sse_h2_topic_publish enqueues one frame on every h2 subscriber stream
// of `topic`; returns the number accepted. Enqueue-only — a publisher never
// blocks on any connection's I/O; per-stream flow control + the pend cap do
// the §13.3 backpressure.
fn cx_sse_h2_topic_publish(topic string, frame string) int {
	cx_sse_h2_lock.lock()
	subs := (cx_sse_h2_subs[topic] or { []H2TopicSub{} }).clone()
	cx_sse_h2_lock.unlock()
	mut delivered := 0
	mut any_dead := false
	for s in subs {
		mut conn := unsafe { &H2ServeConn(s.conn) }
		if conn.enqueue_data(s.stream, frame.bytes(), false) {
			delivered++
		} else {
			any_dead = true
		}
	}
	if any_dead {
		cx_sse_h2_prune(topic)
	}
	return delivered
}

// cx_sse_h2_prune drops subscribers whose stream died or connection closed.
fn cx_sse_h2_prune(topic string) {
	cx_sse_h2_lock.lock()
	subs := cx_sse_h2_subs[topic] or {
		cx_sse_h2_lock.unlock()
		return
	}
	mut kept := []H2TopicSub{}
	for s in subs {
		mut conn := unsafe { &H2ServeConn(s.conn) }
		conn.mu.lock()
		alive := !conn.closed && (s.stream in conn.sse_streams)
		conn.mu.unlock()
		if alive {
			kept << s
		}
	}
	cx_sse_h2_subs[topic] = kept
	cx_sse_h2_lock.unlock()
}

// cx_sse_h2_drop_conn removes every subscription of a closing connection.
fn cx_sse_h2_drop_conn(conn &H2ServeConn) {
	cx_sse_h2_lock.lock()
	for topic, subs in cx_sse_h2_subs {
		mut kept := []H2TopicSub{}
		for s in subs {
			if s.conn != conn {
				kept << s
			}
		}
		cx_sse_h2_subs[topic] = kept
	}
	cx_sse_h2_lock.unlock()
}

// h2s_execute_job — the executor-pool hook for an h2-lane DispatchJob: run
// the SAME transport-neutral dispatch as the fd lane, then complete the
// stream (response frames or SSE promotion). No fd flags / pipelining — h2
// streams are concurrent by construction.
fn h2s_execute_job(mut job DispatchJob) {
	w := dispatch_request(mut job.h, job.method, job.path, job.body, job.xsp, job.hdrs, job.peer)
	mut conn := unsafe { &H2ServeConn(job.h2c) }
	if w.sse && w.sse_topic != '' {
		// SSE-1: an XSP-envelope subscription registers under the topic's
		// envelope sibling key — same topic, negotiated carriage.
		conn.begin_sse_stream(job.h2_stream, sse_topic_key(w.sse_topic, w.sse_xsp),
			w.body)
		return
	}
	if w.sse {
		// the application host's feed (cx-platform-xap#20): the stream is
		// promoted (response HEADERS, no END_STREAM) BEFORE the host sees the
		// virtual descriptor, so its ack and every push follow the HEADERS
		if !conn.begin_sse_vstream(job.h2_stream) {
			return // the stream was reset while the job ran
		}
		vid := sse_vsink_register(&SseVSink{
			h2c: conn
			sid: job.h2_stream
		})
		conn.mu.lock()
		gone := conn.closed
		if !gone {
			conn.vsinks << vid
		}
		conn.mu.unlock()
		if gone {
			sse_vsink_drop(vid) // the connection closed while this job ran
			return
		}
		cx_xap_sse_subscribe_hook(w.sse_rt, vid, w.body, w.sse_delta, w.sse_seq, w.sse_xsp)
		return
	}
	conn.write_response(job.h2_stream, w, job.method.to_upper() == 'HEAD')
}

// h2s_shed_503 — the reactor-side shed when the executor ring is full: a
// constant 503 HEADERS, no evaluation (the §14 discipline on this lane).
fn (mut c H2ServeConn) shed_503(sid u32) {
	c.answer_now(sid, '503')
}

// answer_now ends a live stream with a body-less response of `status` from
// the reactor (no evaluation): the 503 shed, the 431 for a header list past
// SETTINGS_MAX_HEADER_LIST_SIZE.
fn (mut c H2ServeConn) answer_now(sid u32, status string) {
	frame := h2_frame_encode(H2Frame{
		typ:       h2_headers
		flags:     h2_flag_end_headers | h2_flag_end_stream
		stream_id: sid
		payload:   hpack_encode_header_list([
			HpackHeader{':status', status},
			HpackHeader{'content-type', 'text/plain'},
		])
	})
	c.mu.lock()
	if !c.closed && sid in c.live {
		c.outq << frame
		c.live.delete(sid)
		c.wake_locked()
	}
	c.mu.unlock()
}

// h2s_serve_conn — the per-connection owner loop: validate the client
// preface, exchange SETTINGS, assemble streams, dispatch completed
// exchanges to the shared executor pool, and pace reads against the
// outbound drain. All ssl I/O happens here.
fn h2s_serve_conn(mut w H2Wire, hl &ListenerHandler, peer string) {
	hpack_huffman_init()
	mut c := &H2ServeConn{
		ssl:     w.ssl
		handler: unsafe { &ListenerHandler(hl) }
		mu:      sync.new_mutex()
		dec:     new_hpack_decoder(4096)
		peer:    peer
	}
	// (the listener-conf read timeout — h2s_tick — paces this loop's reads)
	// server preface: SETTINGS (the hardened inbound limits, same as the
	// gRPC lane, and the concurrency bound) + a connection-level
	// receive-window grant.
	c.ctl(h2_settings_frame([
		H2Setting{h2_settings_max_concurrent_streams, h2s_max_streams},
		H2Setting{h2_settings_max_frame_size, h2_max_frame_size},
		H2Setting{h2_settings_max_header_list_size, h2_max_header_list_size},
	]))
	c.ctl(h2_window_update(0, h2s_recv_window_grant))
	c.owner = usize(C.pthread_self())
	c.wake = h2_wake_open()
	mut reader := H2FrameReader{}
	mut prebuf := []u8{}
	mut buf := []u8{len: 16384}
	for {
		c.mu.lock()
		armed := c.wake_armed
		c.wake_armed = false
		c.mu.unlock()
		if armed {
			c.wake.drain() // a byte is pending only when a wake was armed
		}
		wb := c.collect_writable()
		if wb.len > 0 {
			w.write(wb) or { break }
		}
		if c.fatal {
			break
		}
		// sleep until the client sends or another thread queues output (the
		// wake pipe); without a pipe the read tick paces, as before
		if !w.wait_readable(&c.wake, 1000) {
			continue
		}
		n := w.read(mut buf) or {
			if tls_err_is_timeout(err) {
				continue
			}
			break
		}
		if n <= 0 {
			break
		}
		mut input := buf[..n].clone()
		if !c.preface_seen {
			prebuf << input
			pf := h2_preface.bytes()
			if prebuf.len < pf.len {
				// a prefix that already differs is refused now, not after
				// the client sends 24 octets (§3.4)
				if prebuf != pf[..prebuf.len] {
					c.conn_error(h2_err_protocol)
				}
				continue
			}
			if prebuf[..pf.len] != pf {
				// not the RFC 9113 §3.4 preface on an h2-negotiated connection —
				// a protocol connection error, never silent acceptance (#223).
				c.conn_error(h2_err_protocol)
				continue
			}
			input = prebuf[pf.len..].clone()
			prebuf = []u8{}
			c.preface_seen = true
		}
		reader.feed(input)
		for {
			if reader.oversized_frame() {
				c.conn_error(h2_err_frame_size)
				break
			}
			f := reader.next() or { break }
			c.handle_frame(f)
			if c.fatal {
				break
			}
		}
	}
	// teardown: mark closed, then purge every SSE registration so a publish
	// can never enqueue to (or a late executor write reach) a dead wire.
	c.mu.lock()
	c.closed = true
	c.sse_streams = map[u32]string{}
	c.live = map[u32]bool{}
	vs := c.vsinks.clone()
	c.vsinks = []int{}
	c.mu.unlock()
	c.wake.close() // after `closed`: no producer signals a closed pipe
	cx_sse_h2_drop_conn(c)
	for vid in vs {
		sse_vsink_drop(vid)
	}
	w.shutdown()
}

// conn_error: a connection error (RFC 9113 §5.4.1) — GOAWAY naming the last
// stream this connection opened and the code; the loop then flushes and
// closes.
fn (mut c H2ServeConn) conn_error(code u32) {
	if c.fatal {
		return
	}
	c.ctl(h2_goaway(c.max_stream, code))
	c.fatal = true
}

// reset_stream: a stream error (§5.4.2) — RST_STREAM `code`; the stream's
// inbound state and outbound queue go, it leaves the live set, and any later
// frame on it is ignored (§5.1 closed: "MUST ignore frames ... after it has
// sent a RST_STREAM").
fn (mut c H2ServeConn) reset_stream(sid u32, code u32) {
	c.streams.delete(sid)
	c.mu.lock()
	if !c.closed {
		c.outq << h2_frame_encode(h2_rst_stream(sid, code))
	}
	c.live.delete(sid)
	c.sse_streams.delete(sid)
	if sid in c.pend {
		mut q := c.pend[sid] or { &H2SendQ{} }
		q.dead = true
		q.chunks = [][]u8{}
		q.bytes = 0
	}
	c.mu.unlock()
	c.mark_ended(sid, 3)
}

// stream_or_conn_error: a stream error on an IDLE stream cannot be a
// RST_STREAM (§5.1: none is sent on an idle stream), so it widens to the
// connection (§5.4: an endpoint may treat a stream error as one).
fn (mut c H2ServeConn) stream_or_conn_error(sid u32, code u32) {
	if sid > c.max_stream {
		c.conn_error(code)
	} else {
		c.reset_stream(sid, code)
	}
}

fn (mut c H2ServeConn) mark_ended(sid u32, how u8) {
	if sid !in c.ended {
		c.ended_q << sid
		if c.ended_q.len >= 2 * h2s_ended_cap {
			for old in c.ended_q[..h2s_ended_cap] {
				c.ended.delete(old)
			}
			c.ended_q = c.ended_q[h2s_ended_cap..].clone()
		}
	}
	c.ended[sid] = how
}

fn (c &H2ServeConn) is_live(sid u32) bool {
	c.mu.lock()
	defer {
		c.mu.unlock()
	}
	return sid in c.live
}

// not_open answers a DATA frame or a completed header block on a stream that
// is not open (§5.1): idle → PROTOCOL_ERROR on the connection; reset by this
// server → ignored; reset by the client → STREAM_CLOSED on the stream; ended
// by the client → STREAM_CLOSED, on the stream while its response is still
// live (half-closed remote), on the connection once it is closed. An id below
// the highest opened that this connection holds no record of was never
// opened (a HEADERS on it: §5.1.1 PROTOCOL_ERROR) or is long closed (DATA:
// STREAM_CLOSED).
fn (mut c H2ServeConn) not_open(sid u32, headers bool) {
	if sid > c.max_stream {
		c.conn_error(h2_err_protocol)
		return
	}
	how := c.ended[sid] or { u8(0) }
	match how {
		3 {}
		2 {
			c.reset_stream(sid, h2s_err_stream_closed)
		}
		1 {
			if c.is_live(sid) {
				c.reset_stream(sid, h2s_err_stream_closed)
			} else {
				c.conn_error(h2s_err_stream_closed)
			}
		}
		else {
			c.conn_error(if headers { h2_err_protocol } else { h2s_err_stream_closed })
		}
	}
}

fn h2s_u32(p []u8, at int) u32 {
	return u32(p[at]) << 24 | u32(p[at + 1]) << 16 | u32(p[at + 2]) << 8 | u32(p[at + 3])
}

// handle_frame — one inbound frame, RFC 9113 §4-§6 (the h2spec-class case
// list is net's vcx/tests/http_h2_conformance_test.v).
fn (mut c H2ServeConn) handle_frame(f H2Frame) {
	// §3.4: the client's preface ends with a SETTINGS frame
	if !c.got_settings {
		if f.typ != h2_settings || f.has_flag(h2_flag_ack) {
			c.conn_error(h2_err_protocol)
			return
		}
		c.got_settings = true
	}
	// §4.3/§6.10: while a header block is open nothing but its CONTINUATION
	// frames may arrive — not another stream's, not PRIORITY, not an
	// extension frame
	if c.hb_sid != 0 && (f.typ != h2_continuation || f.stream_id != c.hb_sid) {
		c.conn_error(h2_err_protocol)
		return
	}
	match f.typ {
		h2_settings {
			c.on_settings(f)
		}
		h2_ping {
			if f.stream_id != 0 {
				c.conn_error(h2_err_protocol) // §6.7
				return
			}
			if f.payload.len != 8 {
				c.conn_error(h2_err_frame_size)
				return
			}
			if !f.has_flag(h2_flag_ack) {
				c.ctl(h2_ping_ack(f.payload))
			}
		}
		h2_window_update {
			if f.payload.len != 4 {
				c.conn_error(h2_err_frame_size) // §6.9
				return
			}
			inc := h2s_u32(f.payload, 0) & 0x7fffffff
			if f.stream_id == 0 {
				if inc == 0 {
					c.conn_error(h2_err_protocol)
				} else if !c.credit(0, inc) {
					c.conn_error(h2_err_flow_control) // §6.9.1
				}
				return
			}
			if f.stream_id > c.max_stream {
				c.conn_error(h2_err_protocol) // §5.1 idle
				return
			}
			if !c.is_live(f.stream_id) {
				return // it may cross the stream's close (§6.9)
			}
			if inc == 0 {
				c.reset_stream(f.stream_id, h2_err_protocol)
			} else if !c.credit(f.stream_id, inc) {
				c.reset_stream(f.stream_id, h2_err_flow_control)
			}
		}
		h2_headers {
			c.on_headers(f)
		}
		h2_continuation {
			if f.stream_id == 0 || c.hb_sid == 0 {
				// §6.10: a CONTINUATION follows a HEADERS/CONTINUATION without
				// END_HEADERS on the same stream, nothing else
				c.conn_error(h2_err_protocol)
				return
			}
			c.hb_conts++
			if c.hb_conts > h2_max_continuation_frames {
				c.conn_error(h2_err_enhance_your_calm)
				return
			}
			c.hb_buf << f.payload
			if c.hb_buf.len > int(h2_max_header_list_size) {
				c.conn_error(h2_err_enhance_your_calm) // #222 header-block cap
				return
			}
			if f.has_flag(h2_flag_end_headers) {
				c.complete_block()
			}
		}
		h2_data {
			c.on_data(f)
		}
		h2_rst_stream {
			if f.stream_id == 0 {
				c.conn_error(h2_err_protocol) // §6.4
				return
			}
			if f.payload.len != 4 {
				c.conn_error(h2_err_frame_size)
				return
			}
			if f.stream_id > c.max_stream {
				c.conn_error(h2_err_protocol) // §5.1 idle
				return
			}
			was_open := f.stream_id in c.streams || c.is_live(f.stream_id)
			c.streams.delete(f.stream_id)
			c.mu.lock()
			c.live.delete(f.stream_id)
			c.sse_streams.delete(f.stream_id)
			if f.stream_id in c.pend {
				mut q := c.pend[f.stream_id] or { &H2SendQ{} }
				q.dead = true
				q.chunks = [][]u8{}
				q.bytes = 0
			}
			c.mu.unlock()
			if was_open {
				c.mark_ended(f.stream_id, 2)
			}
		}
		h2_goaway {
			if f.stream_id != 0 {
				c.conn_error(h2_err_protocol) // §6.8
				return
			}
			if f.payload.len < 8 {
				c.conn_error(h2_err_frame_size)
				return
			}
			// the client is going away: in-flight work finishes; the TCP
			// close (or our drained loop) ends the connection.
		}
		h2s_priority {
			if f.stream_id == 0 {
				c.conn_error(h2_err_protocol) // §6.3
				return
			}
			if f.payload.len != 5 {
				c.stream_or_conn_error(f.stream_id, h2_err_frame_size)
				return
			}
			if h2s_u32(f.payload, 0) & 0x7fffffff == f.stream_id {
				c.stream_or_conn_error(f.stream_id, h2_err_protocol) // §5.3.1
			}
			// otherwise advisory (RFC 9113 deprecates the priority scheme)
		}
		h2s_push_promise {
			c.conn_error(h2_err_protocol) // §8.4: a client never pushes
		}
		else {
			// unknown frame types: ignored (§4.1, §5.5)
		}
	}
}

fn (mut c H2ServeConn) on_settings(f H2Frame) {
	if f.stream_id != 0 {
		c.conn_error(h2_err_protocol) // §6.5
		return
	}
	if f.has_flag(h2_flag_ack) {
		if f.payload.len != 0 {
			c.conn_error(h2_err_frame_size)
		}
		return
	}
	settings := h2_parse_settings(f.payload) or {
		c.conn_error(h2_err_frame_size) // §6.5: length % 6 != 0
		return
	}
	for s in settings {
		match s.id {
			h2_settings_enable_push {
				if s.value > 1 {
					c.conn_error(h2_err_protocol) // §6.5.2
					return
				}
			}
			h2_settings_initial_window_size {
				if i64(s.value) > h2s_window_max {
					c.conn_error(h2_err_flow_control) // §6.5.2
					return
				}
				// §6.9.2: the delta applies to every open stream's send window
				// (it may go negative), and to streams opened later
				c.mu.lock()
				delta := i64(s.value) - c.init_window
				c.init_window = i64(s.value)
				mut over := false
				for _, mut q in c.pend {
					q.window += delta
					if q.window > h2s_window_max {
						over = true
					}
				}
				c.mu.unlock()
				if over {
					c.conn_error(h2_err_flow_control)
					return
				}
			}
			h2_settings_max_frame_size {
				if s.value < 16384 || s.value > 16777215 {
					c.conn_error(h2_err_protocol) // §6.5.2
					return
				}
				c.mu.lock()
				c.max_frame = int(if s.value > h2_max_frame_size {
					h2_max_frame_size
				} else {
					s.value
				})
				c.mu.unlock()
			}
			else {}
		}
	}
	c.ctl(h2_settings_ack())
}

// on_headers opens the connection's header block (§4.3): a request's fields,
// or its trailers. The block is decoded once complete whatever the stream's
// state — HPACK state is per connection, a skipped block desynchronises it.
fn (mut c H2ServeConn) on_headers(f H2Frame) {
	sid := f.stream_id
	if sid == 0 {
		c.conn_error(h2_err_protocol) // §6.2
		return
	}
	if sid > c.max_stream && sid % 2 == 0 {
		c.conn_error(h2_err_protocol) // §5.1.1: client streams are odd
		return
	}
	mut p := f.payload.clone()
	mut pad := 0
	if f.has_flag(h2_flag_padded) {
		if p.len == 0 {
			c.conn_error(h2_err_frame_size)
			return
		}
		pad = int(p[0])
		p = p[1..].clone()
	}
	mut err := u32(0)
	if f.has_flag(h2_flag_priority) {
		if p.len < 5 {
			c.conn_error(h2_err_frame_size)
			return
		}
		if h2s_u32(p, 0) & 0x7fffffff == sid {
			err = h2_err_protocol // §5.3.1: a stream cannot depend on itself
		}
		p = p[5..].clone()
	}
	if pad > p.len {
		c.conn_error(h2_err_protocol) // §6.2: padding at least the payload
		return
	}
	c.hb_new = sid > c.max_stream
	if c.hb_new {
		c.max_stream = sid
	}
	c.hb_sid = sid
	c.hb_buf = p[..p.len - pad].clone()
	c.hb_es = f.has_flag(h2_flag_end_stream)
	c.hb_conts = 0
	c.hb_err = err
	if c.hb_buf.len > int(h2_max_header_list_size) {
		c.conn_error(h2_err_enhance_your_calm) // #222 header-block cap
		return
	}
	if f.has_flag(h2_flag_end_headers) {
		c.complete_block()
	}
}

// complete_block decodes the finished header block and routes it: a new
// stream's request, an open stream's trailers, or a stream that is not open.
fn (mut c H2ServeConn) complete_block() {
	sid := c.hb_sid
	es := c.hb_es
	serr := c.hb_err
	is_new := c.hb_new
	block := c.hb_buf
	c.hb_sid = 0
	c.hb_buf = []u8{}
	hdrs := c.dec.decode_capped(block, int(h2_max_header_list_size)) or {
		c.conn_error(h2_err_compression) // #223: malformed HPACK, never swallowed
		return
	}
	over := c.dec.over_list
	if mut st := c.streams[sid] {
		// trailers (§8.1): END_STREAM, and no pseudo-header
		if !es || over || h2s_field_problem(hdrs, true) != '' {
			c.reset_stream(sid, h2_err_protocol)
			return
		}
		st.stream_done = true
		c.maybe_dispatch(sid)
		return
	}
	if !is_new {
		c.not_open(sid, true)
		return
	}
	// a new stream
	c.mu.lock()
	refused := u32(c.live.len) >= h2s_max_streams
	if !refused {
		c.live[sid] = true
	}
	c.mu.unlock()
	if refused {
		c.mark_ended(sid, 3)
		c.ctl(h2_rst_stream(sid, h2s_err_refused_stream)) // §5.1.2: safe to retry
		return
	}
	if serr != 0 {
		c.reset_stream(sid, serr)
		return
	}
	if over {
		// §10.5.1: a field list past SETTINGS_MAX_HEADER_LIST_SIZE gets 431
		c.mark_ended(sid, if es { u8(1) } else { u8(3) })
		c.answer_now(sid, '431')
		if !es {
			// the body it may still send is not wanted (§8.1: NO_ERROR)
			c.ctl(h2_rst_stream(sid, h2_err_no_error))
		}
		return
	}
	if h2s_field_problem(hdrs, false) != '' {
		c.reset_stream(sid, h2_err_protocol) // §8.1.1 malformed
		return
	}
	mut st := &H2SrvStream{
		stream_done: es
		recv_window: 65535
	}
	for h in hdrs {
		if prev := st.headers[h.name] {
			// §8.2.3: cookie crumbs join with "; ", other repeats with ", "
			st.headers[h.name] = prev + if h.name == 'cookie' { '; ' } else { ', ' } + h.value
		} else {
			st.headers[h.name] = h.value
		}
	}
	if cl := st.headers['content-length'] {
		if cl == '' || !cl.bytes().all(it >= `0` && it <= `9`) || cl.len > 18 {
			c.reset_stream(sid, h2_err_protocol)
			return
		}
		st.clen = cl.i64()
	}
	c.streams[sid] = st
	c.maybe_dispatch(sid)
}

// h2s_field_problem — RFC 9113 §8.2/§8.3 on a request's (or its trailers')
// decoded fields; '' when well formed. Each problem is a malformed request
// (a stream PROTOCOL_ERROR): field names are lower-case tokens; values carry
// no NUL/CR/LF and no leading or trailing space; the pseudo-headers come first,
// once each, only the request ones (never in trailers); the connection-specific
// fields of HTTP/1.1 are refused and TE says only "trailers"; :method,
// :scheme and a :path that is origin-form (or `*` for OPTIONS) are present —
// a CONNECT carries :authority and neither of the others; a host field
// disagreeing with :authority is refused. These are the shapes an h2→h1
// bridge would otherwise turn into a smuggled request.
fn h2s_field_problem(hdrs []HpackHeader, trailers bool) string {
	mut regular := false
	mut seen := map[string]string{}
	mut host := ''
	for h in hdrs {
		n := h.name
		if n == '' {
			return 'an empty field name'
		}
		for b in h.value.bytes() {
			if b == 0 || b == `\r` || b == `\n` {
				return 'NUL/CR/LF in ${n}'
			}
		}
		v := h.value
		if v.len > 0 && (v[0] == ` ` || v[0] == `\t` || v[v.len - 1] == ` `
			|| v[v.len - 1] == `\t`) {
			return 'leading/trailing whitespace in ${n}'
		}
		if n[0] == `:` {
			if trailers {
				return 'a pseudo-header in trailers'
			}
			if regular {
				return 'a pseudo-header after a regular field'
			}
			if n !in [':method', ':scheme', ':path', ':authority'] {
				return 'pseudo-header ${n}'
			}
			if n in seen {
				return 'a repeated ${n}'
			}
			seen[n] = v
			continue
		}
		regular = true
		for b in n.bytes() {
			ok := (b >= `a` && b <= `z`) || (b >= `0` && b <= `9`) || b in [`!`, `#`, `$`,
				`%`, `&`, `'`, `*`, `+`, `-`, `.`, `^`, `_`, `\``, `|`, `~`]
			if !ok {
				return 'field name ${n}'
			}
		}
		if n in ['connection', 'keep-alive', 'proxy-connection', 'transfer-encoding', 'upgrade'] {
			return 'connection-specific ${n}'
		}
		if n == 'te' && v != 'trailers' {
			return 'te: ${v}'
		}
		if n == 'host' {
			host = v
		}
	}
	if trailers {
		return ''
	}
	method := seen[':method'] or { return 'no :method' }
	if method == '' {
		return 'an empty :method'
	}
	if method == 'CONNECT' {
		if ':scheme' in seen || ':path' in seen || seen[':authority'] or { '' } == '' {
			return 'a CONNECT without :authority or with :scheme/:path'
		}
		return ''
	}
	if (seen[':scheme'] or { '' }) == '' {
		return 'no :scheme'
	}
	path := seen[':path'] or { return 'no :path' }
	if !(path.starts_with('/') || (path == '*' && method == 'OPTIONS')) {
		return ':path ${path}'
	}
	if host != '' {
		if auth := seen[':authority'] {
			if auth != '' && auth != host {
				return 'host disagrees with :authority'
			}
		}
	}
	return ''
}

// on_data — §6.1: DATA on an open stream feeds its body; it counts against
// both receive windows whole (padding included) and is re-credited whole as
// it is consumed. On a stream that is not open it gets §5.1's answer.
fn (mut c H2ServeConn) on_data(f H2Frame) {
	sid := f.stream_id
	if sid == 0 {
		c.conn_error(h2_err_protocol)
		return
	}
	if f.has_flag(h2_flag_padded) && (f.payload.len == 0 || int(f.payload[0]) >= f.payload.len) {
		c.conn_error(h2_err_protocol) // §6.1: padding at least the payload
		return
	}
	flen := i64(f.payload.len)
	c.recv_conn -= flen
	if c.recv_conn < 0 {
		c.conn_error(h2_err_flow_control) // §6.9: past the connection window
		return
	}
	// the connection credit goes back once half the grant is consumed — a
	// WINDOW_UPDATE per DATA frame was one more TLS record and write per
	// small request (§6.9: when to send one is the receiver's choice)
	c.recv_unacked += flen
	if c.recv_unacked >= i64(h2s_recv_window_grant) / 2 {
		c.ctl(h2_window_update(0, u32(c.recv_unacked)))
		c.recv_conn += c.recv_unacked
		c.recv_unacked = 0
	}
	mut st := c.streams[sid] or {
		c.not_open(sid, false)
		return
	}
	if st.stream_done {
		c.not_open(sid, false)
		return
	}
	st.recv_window -= flen
	if st.recv_window < 0 {
		c.reset_stream(sid, h2_err_flow_control)
		return
	}
	payload := h2_data_payload(f)
	if st.data.len + payload.len > h2s_body_cap {
		c.reset_stream(sid, h2_err_enhance_your_calm)
		return
	}
	st.data << payload
	if f.has_flag(h2_flag_end_stream) {
		st.stream_done = true
	} else if flen > 0 {
		c.ctl(h2_window_update(sid, u32(flen)))
		st.recv_window += flen
	}
	c.maybe_dispatch(sid)
}

// maybe_dispatch enqueues one completed exchange (headers done + half-close)
// onto the shared executor pool; ring-full sheds an inline 503 HEADERS.
fn (mut c H2ServeConn) maybe_dispatch(sid u32) {
	mut st := c.streams[sid] or { return }
	if !st.stream_done || st.dispatched {
		return
	}
	if st.clen >= 0 && st.clen != i64(st.data.len) {
		c.reset_stream(sid, h2_err_protocol) // §8.1.1: content-length disagrees
		return
	}
	st.dispatched = true
	method := st.headers[':method'] or { '' }
	path := st.headers[':path'] or { '/' }
	authority := st.headers[':authority'] or { '' }
	mut hdrs := []WireHeader{}
	mut xsp := XspReqHdrs{}
	if authority != '' {
		hdrs << WireHeader{
			name:  'host'
			value: authority
		}
	}
	for k, v in st.headers {
		if k.starts_with(':') || (k == 'host' && authority != '') {
			continue
		}
		if k == 'xsp-channel' {
			xsp.channel = v
		} else if k == 'xsp-counter' {
			xsp.counter = v
		} else if k == 'xsp-proof' {
			xsp.proof = v
		}
		hdrs << WireHeader{
			name:  k
			value: v
		}
	}
	job := DispatchJob{
		h:         c.handler
		method:    method
		path:      path
		body:      st.data.bytestr()
		xsp:       xsp
		hdrs:      hdrs
		fd:        -1
		peer:      c.peer
		h2c:       c
		h2_stream: sid
	}
	c.streams.delete(sid)
	c.mark_ended(sid, 1) // half-closed (remote) until the response ends
	if cx_disp_try_push(job) {
		cx_dispatch_wake_one()
	} else {
		c.shed_503(sid)
	}
}
