module code

// http_fault_inject_test.v — ROOT AREA A5 (cx-private#2082 AREAS-1 (a)): a
// failed or cut read is never reported as a good answer. ONE fault-injection
// table over EVERY response reader of the http client, each driven against a
// loopback stub that answers one way and then ends the connection one way:
//
//   h*  http_do_single, fresh dial and pooled keep-alive conn (the reader every
//       http verb, the store's s3 / http transport and module fetch go through)
//   p*  the forward-proxy CONNECT reader (http_proxy_connect) and the
//       absolute-form forward of a plain http target through a proxy
//   s*  sse-connect's open reader and its event reader (http_sse_open_source,
//       http_sse_receive / http_sse_read_frame)
//   w*  ws-connect's upgrade reader (http_ws_dial)
//
// The faults: no listener (transport failure), an answered 401 / 404 / 5xx, a
// body cut short (framed: Content-Length / chunked; unframed: no framing), a
// head cut short, a reset mid-body (SO_LINGER {on, 0}: RST, not FIN).
//
// The rule asserted: a cut or reset read is an [err], never a [response] (nor
// an sse event list / a ws connection) — never a short, empty or partial good
// answer. An answered status (401 / 404 / 5xx) whose bytes arrived whole is a
// [response] VALUE with that status and exactly those bytes (http-client.md
// §2.4: a status is information, not a fault) — never a 200, never a short
// body. c* rows are controls: the same reader on a whole answer.
//
// Each row prints 'FI ROW <id> GREEN|RED want ... got ...' so one run is the
// whole table.
import cx
import net
import crypto.sha1
import encoding.base64
import sync.stdatomic
import time

// fi_reset — SO_LINGER {on, 0} then close: the peer gets an RST, not a FIN.
// struct linger is {int l_onoff; int l_linger;} on darwin and linux.
fn fi_reset(handle int) {
	lg := [i32(1), i32(0)]!
	C.setsockopt(i32(handle), i32(C.SOL_SOCKET), i32(C.SO_LINGER), voidptr(&lg[0]), u32(8))
	net.close(handle) or {}
}

// FiStep — the answer to the i-th request on a connection: bytes (with
// '{ACCEPT}' replaced by the ws accept for the request's key), then
// end = 'keep' (read the next request), 'fin' or 'reset' wait_ms after the
// write.
struct FiStep {
	bytes   string
	end     string = 'fin'
	wait_ms int    = 50
}

@[heap]
struct FiSrv {
mut:
	listener &net.TcpListener
	port     int
	accepts  u64 // stdatomic
	requests u64 // stdatomic
	stopping u64 // stdatomic: set by stop(); the loop drops the wake dial and returns
	steps    []FiStep
	loop     thread
}

// fi_pool_clear — test isolation: every row's stub listens on 127.0.0.1:0 and
// the client pool is process-global and keyed by origin, so a row whose stub
// gets a port an earlier row used (Linux recycles a freed port) would be served
// on the earlier row's live pooled connection. Each stub start closes and drops
// every idle pooled connection first. Test only.
fn fi_pool_clear() {
	mut to_close := []&HttpPoolConn{}
	g_http_pool_mu.lock()
	for _, list in g_http_pool {
		for c in list {
			to_close << c
		}
	}
	g_http_pool.clear()
	g_http_pool_total = 0
	g_http_pool_mu.unlock()
	for mut c in to_close {
		c.pool_close()
	}
}

fn fi_srv_start(steps []FiStep) &FiSrv {
	fi_pool_clear()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	addr := listener.addr() or { panic('addr: ${err.msg()}') }
	mut s := &FiSrv{
		listener: listener
		port:     int(addr.port() or { panic('port') })
		steps:    steps
	}
	s.loop = spawn fi_srv_loop(mut s)
	return s
}

// stop — the accept thread is gone BEFORE the listener fd is closed
// (https://github.com/cx-home/cx-core-code/issues/340). Closing first let a
// thread parked in select (or just about to accept) wake after the fd NUMBER
// had been handed to the next row's listener (Linux reuses the lowest free
// fd), accept the next row's client and answer it with this row's step. So:
// flag, wake the thread with one dial it drops, join it, then close.
fn (mut s FiSrv) stop() {
	stdatomic.store_u64(&s.stopping, 1)
	mut wake := net.dial_tcp('127.0.0.1:${s.port}') or { panic('fi stop: wake dial: ${err.msg()}') }
	wake.close() or {}
	s.loop.wait()
	s.listener.close() or {}
}

fn fi_srv_loop(mut s FiSrv) {
	for {
		mut conn := s.listener.accept() or { return }
		if stdatomic.load_u64(&s.stopping) != 0 {
			conn.close() or {}
			return
		}
		stdatomic.add_u64(&s.accepts, 1)
		spawn fi_srv_conn(mut s, mut conn)
	}
}

fn fi_ws_accept(req string) string {
	mut key := ''
	for line in req.split('\r\n') {
		if line.to_lower().starts_with('sec-websocket-key:') {
			key = line.all_after(':').trim_space()
		}
	}
	return base64.encode(sha1.sum((key + ws_guid).bytes()))
}

fn fi_srv_conn(mut s FiSrv, mut conn net.TcpConn) {
	for st in s.steps {
		mut req := []u8{}
		for {
			mut tmp := []u8{len: 4096}
			n := conn.read(mut tmp) or {
				conn.close() or {}
				return
			}
			if n <= 0 {
				conn.close() or {}
				return
			}
			req << tmp[..n]
			if req.bytestr().contains('\r\n\r\n') {
				break
			}
		}
		stdatomic.add_u64(&s.requests, 1)
		mut out := st.bytes
		if out.contains('{ACCEPT}') {
			out = out.replace('{ACCEPT}', fi_ws_accept(req.bytestr()))
		}
		conn.write_string(out) or {}
		if st.end == 'keep' {
			continue
		}
		time.sleep(st.wait_ms * time.millisecond)
		if st.end == 'reset' {
			fi_reset(conn.sock.handle)
		} else {
			conn.close() or {}
		}
		return
	}
	conn.close() or {}
}

// fi_dead_port — a loopback port with no listener (bound, then closed).
fn fi_dead_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	p := int((l.addr() or { panic('addr') }).port() or { panic('port') })
	l.close() or {}
	return p
}

fn fi_is(r cx.Node, name string) bool {
	return r.is_element() && r.element_head().name == name
}

fn fi_desc(r cx.Node) string {
	if is_err_value(r) {
		return 'err ${err_code_of(r)}'
	}
	if fi_is(r, 'response') {
		return 'response ${http_response_status(r)} body ${http_body_octets(r.element()).len} bytes'
	}
	if r.is_element() {
		e := r.element()
		return '[${e.name}] ${e.items.len} items'
	}
	return 'other node'
}

// fi_err — the row's answer is an [err] (any code): never a good answer.
fn fi_err(row string, r cx.Node) bool {
	ok := is_err_value(r) && !fi_is(r, 'response')
	eprintln('FI ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want err, got ${fi_desc(r)}')
	return ok
}

// fi_resp — the row's answer is a [response] with this status and exactly
// these body bytes.
fn fi_resp(row string, r cx.Node, status int, body string) bool {
	mut ok := fi_is(r, 'response') && !is_err_value(r) && http_response_status(r) == status
	if ok {
		ok = http_body_octets(r.element()) == body.bytes()
	}
	eprintln('FI ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want response ${status} body ${body.len} bytes, got ${fi_desc(r)}')
	return ok
}

fn fi_get(port int) cx.Node {
	return http_do_single('GET', 'http://127.0.0.1:${port}/x', [][]string{}, []u8{},
		HttpReqOpts{})
}

fn fi_one(st FiStep) cx.Node {
	caps_set_all()
	mut s := fi_srv_start([st])
	r := fi_get(s.port)
	s.stop()
	return r
}

const fi_sixty = 'x'.repeat(60)

// ── h: http_do_single ────────────────────────────────────────────────────

fn test_fi_h1_no_listener() {
	caps_set_all()
	assert fi_err('h1 transport failure (no listener)', fi_get(fi_dead_port()))
}

fn test_fi_h2_401_whole() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 401 Unauthorized\r\nContent-Length: 6\r\nConnection: close\r\n\r\ndenied'
	})
	assert fi_resp('h2 auth rejected 401 (whole)', r, 401, 'denied')
}

fn test_fi_h3_503_whole() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 503 Service Unavailable\r\nContent-Length: 4\r\nConnection: close\r\n\r\nbusy'
	})
	assert fi_resp('h3 5xx 503 (whole)', r, 503, 'busy')
}

fn test_fi_h4_404_whole() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnone'
	})
	assert fi_resp('h4 404 (whole)', r, 404, 'none')
}

fn test_fi_h5_framed_cut_fin() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${fi_sixty}'
	})
	assert fi_err('h5 framed body cut (Content-Length 100, 60 bytes, FIN)', r)
}

fn test_fi_h6_chunked_cut_fin() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n3c\r\n${fi_sixty}\r\n'
	})
	assert fi_err('h6 chunked body cut (no zero chunk, FIN)', r)
}

fn test_fi_h7_unframed_reset() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n${fi_sixty}'
		end:   'reset'
	})
	assert fi_err('h7 unframed body, reset mid-body', r)
}

fn test_fi_h8_framed_reset() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${fi_sixty}'
		end:   'reset'
	})
	assert fi_err('h8 framed body, reset mid-body', r)
}

fn test_fi_h9_head_cut_fin() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nX-Pad: '
	})
	assert fi_err('h9 head cut (no blank line, FIN)', r)
}

fn test_fi_h10_401_body_cut() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 401 Unauthorized\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${fi_sixty}'
	})
	assert fi_err('h10 401 with its framed body cut (FIN)', r)
}

fn test_fi_h11_pooled_second_cut() {
	caps_set_all()
	mut s := fi_srv_start([
		FiStep{
			bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello'
			end:   'keep'
		},
		FiStep{
			bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: keep-alive\r\n\r\n${fi_sixty}'
		},
	])
	r1 := fi_get(s.port)
	first := fi_resp('h11-first pooled conn, first answer whole', r1, 200, 'hello')
	r2 := fi_get(s.port)
	s.stop()
	second := fi_err('h11 pooled conn, second framed body cut (FIN)', r2)
	assert first && second
}

fn test_fi_h12_pooled_second_reset() {
	caps_set_all()
	mut s := fi_srv_start([
		FiStep{
			bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello'
			end:   'keep'
		},
		FiStep{
			bytes: 'HTTP/1.1 200 OK\r\nConnection: keep-alive\r\n\r\n${fi_sixty}'
			end:   'reset'
		},
	])
	r1 := fi_get(s.port)
	first := fi_resp('h12-first pooled conn, first answer whole', r1, 200, 'hello')
	r2 := fi_get(s.port)
	s.stop()
	second := fi_err('h12 pooled conn, second unframed body reset mid-body', r2)
	assert first && second
}

fn test_fi_c1_whole_control() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 60\r\nConnection: close\r\n\r\n${fi_sixty}'
	})
	assert fi_resp('c1 control: framed body whole', r, 200, fi_sixty)
}

fn test_fi_c2_unframed_fin_control() {
	r := fi_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n${fi_sixty}'
	})
	assert fi_resp('c2 control: unframed body ended by FIN', r, 200, fi_sixty)
}

// ── p: forward proxy ─────────────────────────────────────────────────────

fn fi_via_proxy(target string, proxy_port int) cx.Node {
	return http_do_single('GET', target, [][]string{}, []u8{}, HttpReqOpts{
		proxy:      'http://127.0.0.1:${proxy_port}'
		timeout_ms: 5000
	})
}

fn fi_connect_row(row string, st FiStep) bool {
	caps_set_all()
	mut s := fi_srv_start([st])
	r := fi_via_proxy('https://127.0.0.1:9/x', s.port)
	s.stop()
	return fi_err(row, r)
}

fn test_fi_p1_proxy_no_listener() {
	caps_set_all()
	assert fi_err('p1 CONNECT: proxy transport failure (no listener)', fi_via_proxy('https://127.0.0.1:9/x',
		fi_dead_port()))
}

fn test_fi_p2_proxy_407() {
	assert fi_connect_row('p2 CONNECT answered 407', FiStep{
		bytes: 'HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n'
	})
}

fn test_fi_p3_proxy_502() {
	assert fi_connect_row('p3 CONNECT answered 502', FiStep{
		bytes: 'HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n'
	})
}

fn test_fi_p4_proxy_head_cut() {
	assert fi_connect_row('p4 CONNECT head cut (FIN)', FiStep{
		bytes: 'HTTP/1.1 200 Connection established\r\nX-Pad: '
	})
}

fn test_fi_p5_proxy_head_reset() {
	assert fi_connect_row('p5 CONNECT head cut by reset', FiStep{
		bytes: 'HTTP/1.1 200 Connection established\r\nX-Pad: '
		end:   'reset'
	})
}

fn test_fi_p6_forward_framed_cut() {
	caps_set_all()
	mut s := fi_srv_start([
		FiStep{
			bytes: 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${fi_sixty}'
		},
	])
	r := fi_via_proxy('http://127.0.0.1:9/x', s.port)
	s.stop()
	assert fi_err('p6 absolute-form forward: framed body cut (FIN)', r)
}

// ── s: sse-connect ───────────────────────────────────────────────────────

fn fi_sse_open(port int) cx.Node {
	return http_sse_open_source('http://127.0.0.1:${port}/events', http_null(), '')
}

fn fi_sse_close(src cx.Node) {
	if id := net_handle_id(src) {
		net_close_id(id)
	}
}

fn fi_sse_one(st FiStep) cx.Node {
	caps_set_all()
	mut s := fi_srv_start([st])
	r := fi_sse_open(s.port)
	s.stop()
	if fi_is(r, 'sse-source') {
		fi_sse_close(r)
	}
	return r
}

fn test_fi_s1_no_listener() {
	caps_set_all()
	r := fi_sse_open(fi_dead_port())
	assert fi_err('s1 sse open: transport failure (no listener)', r)
}

fn test_fi_s2_401_whole() {
	r := fi_sse_one(FiStep{
		bytes: 'HTTP/1.1 401 Unauthorized\r\nContent-Length: 6\r\nConnection: close\r\n\r\ndenied'
	})
	assert fi_resp('s2 sse open: 401 (whole)', r, 401, 'denied')
}

fn test_fi_s3_503_body_cut() {
	r := fi_sse_one(FiStep{
		bytes: 'HTTP/1.1 503 Service Unavailable\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${fi_sixty}'
	})
	assert fi_err('s3 sse open: 503 with its framed body cut (FIN)', r)
}

fn test_fi_s4_500_chunked_whole() {
	r := fi_sse_one(FiStep{
		bytes: 'HTTP/1.1 500 Internal Server Error\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n4\r\nbusy\r\n0\r\n\r\n'
	})
	assert fi_resp('s4 sse open: 500 chunked (whole) -> the dechunked body', r, 500,
		'busy')
}

fn test_fi_s5_head_cut() {
	r := fi_sse_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nX-Pad: '
		end:   'reset'
	})
	assert fi_err('s5 sse open: head cut by reset (no blank line)', r)
}

fn test_fi_s5f_head_cut_fin() {
	r := fi_sse_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nX-Pad: '
	})
	assert fi_err('s5f sse open: head cut by FIN (no blank line)', r)
}

fn test_fi_c5_sse_whole_head_control() {
	r := fi_sse_one(FiStep{
		bytes: 'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: keep-alive\r\n\r\n'
		end:   'keep'
	})
	ok := fi_is(r, 'sse-source')
	eprintln('FI ROW c5 ${if ok { 'GREEN' } else { 'RED' }} sse open control: a whole 200 event-stream head -> an [sse-source], got ${fi_desc(r)}')
	assert ok
}

// fi_sse_stream opens a 200 event stream holding one whole event and one
// partial event, ended `end`, and receives up to 5 events.
fn fi_sse_stream(end string) (cx.Node, cx.Node) {
	caps_set_all()
	mut s := fi_srv_start([
		FiStep{
			bytes:   'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: keep-alive\r\n\r\nid: 1\ndata: one\n\nid: 2\ndata: tw'
			end:     end
			wait_ms: 300
		},
	])
	src := fi_sse_open(s.port)
	if !fi_is(src, 'sse-source') {
		s.stop()
		return src, src
	}
	time.sleep(600 * time.millisecond)
	r := http_sse_receive(src, 5, 2000)
	fi_sse_close(src)
	s.stop()
	return src, r
}

// fi_sse_walk opens a 200 event stream holding one whole event and one
// partial event, ended `end` 300 ms after the write, with these sse-connect
// opts; the stub's listener is closed once the stream is open (a re-dial finds
// no listener). It then walks the source with the sse-events walker
// (`[?for [in $ev [$http-sse-events $src]] [yield $ev]]`) and returns the open
// answer and the walk's items (an eval error is returned as the last item).
fn fi_sse_walk(end string, opts cx.Node) (cx.Node, []cx.Node) {
	caps_set_all()
	mut s := fi_srv_start([
		FiStep{
			bytes:   'HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: keep-alive\r\n\r\nid: 1\ndata: one\n\nid: 2\ndata: tw'
			end:     end
			wait_ms: 300
		},
	])
	src := http_sse_open_source('http://127.0.0.1:${s.port}/events', opts, '')
	s.stop()
	if !fi_is(src, 'sse-source') {
		return src, []cx.Node{}
	}
	e := src.element()
	mut lit := '[sse-source'
	for a in e.attrs {
		v := cx.scalar_value_str_public(a.value)
		if a.name in ['fd', 'retry', 'max-reconnect', 'max-event-bytes'] {
			lit += ' ${a.name}=${v}'
		} else {
			lit += " ${a.name}='${v}'"
		}
	}
	lit += ']'
	mut env := new_env()
	mut items := []cx.Node{}
	p := cx.parse_program('[?for [in \$ev [\$http-sse-events ${lit}]] [yield \$ev]]') or {
		items << mk_err('cx-err:CXER0000', 'parse: ${err.msg()}')
		fi_sse_close(src)
		return src, items
	}
	r := eval(p.body, mut env) or {
		items << mk_err('cx-err:CXER0000', 'eval: ${err.msg()}')
		fi_sse_close(src)
		return src, items
	}
	if is_err_value(r) {
		items << r
	} else if r.is_element() {
		items << r.element().items
	} else if r.is_array_node() {
		items << r.array_node().items
	} else {
		items << r
	}
	fi_sse_close(src)
	return src, items
}

fn fi_walk_desc(items []cx.Node) string {
	mut ds := []string{}
	for it in items {
		ds << fi_desc(it)
	}
	return '${items.len} items [${ds.join(', ')}]'
}

// fi_walk_events — how many leading items are [event]s (not errs).
fn fi_walk_events(items []cx.Node) int {
	mut n := 0
	for it in items {
		if is_err_value(it) || !fi_is(it, 'event') {
			break
		}
		n++
	}
	return n
}

fn test_fi_s6a_stream_reset_reconnect_exhausted_control() {
	opts := cx.mk_map([cx.mk_entry('retry', cx.mk_string('10')),
		cx.mk_entry('max-reconnect', cx.mk_string('2'))])
	src, items := fi_sse_walk('reset', opts)
	mut ok := fi_is(src, 'sse-source') && items.len == 2 && fi_walk_events(items) == 1
	if ok {
		ok = is_err_value(items[1]) && err_code_of(items[1]).contains('CXER4549')
	}
	eprintln('FI ROW s6a ${if ok { 'GREEN' } else { 'RED' }} want the one whole event then err CXER4549 (reconnect on, no listener left), got ${fi_walk_desc(items)}')
	assert ok
}

fn test_fi_s6b_stream_reset_no_reconnect() {
	opts := cx.mk_map([cx.mk_entry('reconnect', cx.mk_string('false'))])
	src, items := fi_sse_walk('reset', opts)
	mut ok := fi_is(src, 'sse-source') && items.len == 2 && fi_walk_events(items) == 1
	if ok {
		ok = is_err_value(items[1])
	}
	eprintln('FI ROW s6b ${if ok { 'GREEN' } else { 'RED' }} want the one whole event then an err (reconnect=false, stream reset mid-event), got ${fi_walk_desc(items)}')
	assert ok
}

// c6 — control of s6b through the walker: reconnect=false, the stream ended by
// a clean FIN mid-event -> the one whole event and no err (the partial event is
// dropped at a clean end; #333's read_failed flag must not turn a FIN into an err).
fn test_fi_c6_walk_fin_no_reconnect_control() {
	opts := cx.mk_map([cx.mk_entry('reconnect', cx.mk_string('false'))])
	src, items := fi_sse_walk('fin', opts)
	ok := fi_is(src, 'sse-source') && items.len == 1 && fi_walk_events(items) == 1
	eprintln('FI ROW c6 ${if ok { 'GREEN' } else { 'RED' }} want the one whole event and no err (reconnect=false, clean FIN mid-event, walked), got ${fi_walk_desc(items)}')
	assert ok
}

fn test_fi_c3_stream_fin_control() {
	src, r := fi_sse_stream('fin')
	mut ok := fi_is(src, 'sse-source') && r.is_element() && !is_err_value(r)
	if ok {
		e := r.element()
		ok = e.items.len == 1
	}
	eprintln('FI ROW c3 ${if ok { 'GREEN' } else { 'RED' }} want the one whole event (the partial one dropped at a clean end), got ${fi_desc(r)}')
	assert ok
}

// ── w: ws-connect ────────────────────────────────────────────────────────

fn fi_ws(port int) cx.Node {
	return http_ws_dial('ws://127.0.0.1:${port}/ws', http_null())
}

fn fi_ws_one(st FiStep) cx.Node {
	caps_set_all()
	mut s := fi_srv_start([st])
	r := fi_ws(s.port)
	s.stop()
	if !is_err_value(r) && !fi_is(r, 'response') {
		if id := net_handle_id(r) {
			net_close_id(id)
		}
	}
	return r
}

const fi_ws_head = 'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {ACCEPT}\r\n'

fn test_fi_w1_no_listener() {
	caps_set_all()
	assert fi_err('w1 ws dial: transport failure (no listener)', fi_ws(fi_dead_port()))
}

fn test_fi_w2_401_whole() {
	r := fi_ws_one(FiStep{
		bytes: 'HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'
	})
	ok := fi_is(r, 'response') && !is_err_value(r) && http_response_status(r) == 401
	eprintln('FI ROW w2 ${if ok { 'GREEN' } else { 'RED' }} ws dial: 401 -> a [response status=401] value, got ${fi_desc(r)}')
	assert ok
}

fn test_fi_w3_101_head_reset() {
	r := fi_ws_one(FiStep{
		bytes: fi_ws_head
		end:   'reset'
	})
	assert fi_err('w3 ws dial: 101 head cut by reset before its blank line', r)
}

fn test_fi_w3f_101_head_fin() {
	r := fi_ws_one(FiStep{
		bytes: fi_ws_head
	})
	assert fi_err('w3f ws dial: 101 head cut by FIN before its blank line', r)
}

fn test_fi_w4_status_line_only_fin() {
	r := fi_ws_one(FiStep{
		bytes: 'HTTP/1.1 101 Switching Protocols\r\n'
	})
	assert fi_err('w4 ws dial: head cut after the status line (FIN)', r)
}

fn test_fi_c4_ws_whole_control() {
	r := fi_ws_one(FiStep{
		bytes: fi_ws_head + '\r\n'
		end:   'keep'
	})
	ok := !is_err_value(r) && !fi_is(r, 'response') && r.is_element()
	eprintln('FI ROW c4 ${if ok { 'GREEN' } else { 'RED' }} ws dial control: a whole 101 -> a connection, got ${fi_desc(r)}')
	assert ok
}

// ── z: the stub itself (https://github.com/cx-home/cx-core-code/issues/340) ─
//
// A row must be answered by its own stub. Row A's stub answers once, stops,
// and row B's stub starts at once (as fi_one does row after row). If A's
// accept thread outlives A's stop it can wake after A's listener fd is closed
// and the same fd NUMBER is B's listener (Linux hands out the lowest free fd),
// then accept B's client and answer it with A's step. z1 runs that hand-over
// 200 times and asserts B always got B's answer; it prints how often the fd
// number was reused (the window exists) and how often A's answer reached B.
fn test_fi_z1_stub_does_not_answer_the_next_row() {
	caps_set_all()
	cycles := 200
	mut reused := 0
	mut stolen := 0
	mut other := 0
	for _ in 0 .. cycles {
		mut a := fi_srv_start([FiStep{
			bytes:   'HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\nConnection: close\r\n\r\nnone'
			wait_ms: 0
		}])
		ra := fi_get(a.port)
		if !(fi_is(ra, 'response') && http_response_status(ra) == 404) {
			other++
		}
		a_fd := a.listener.sock.handle
		a.stop()
		mut b := fi_srv_start([FiStep{
			bytes:   'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
			wait_ms: 0
		}])
		if b.listener.sock.handle == a_fd {
			reused++
		}
		rb := fi_get(b.port)
		b.stop()
		if fi_is(rb, 'response') && http_response_status(rb) == 404 {
			stolen++
		} else if !(fi_is(rb, 'response') && http_response_status(rb) == 200
			&& http_body_octets(rb.element()) == 'ok'.bytes()) {
			other++
		}
	}
	ok := stolen == 0 && other == 0
	eprintln('FI ROW z1 ${if ok { 'GREEN' } else { 'RED' }} want every row answered by its own stub, got ${stolen} of ${cycles} rows answered by the previous row stub (404), ${other} other, listener fd number reused ${reused} of ${cycles}')
	assert ok
}
