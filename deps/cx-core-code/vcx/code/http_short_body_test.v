module code

// http_short_body_test.v — https://github.com/cx-home/cx-core-code/issues/331:
// a response body shorter than its declared framing is an [err] CXER4536
// (E_HTTP_PROTOCOL), never a [response]; a body with no framing ends at EOF.
// Every row goes through http_do_single against a loopback stub server (the
// pool_srv shape of code_module_umbrella_test.v) that answers the i-th request
// on a connection with resps[i] and closes the connection after the last one.
// It counts accepted connections and requests read.
//
// a* Content-Length short, b* chunked cut or malformed, c* complete controls,
// d1 no framing to EOF, e* no-body responses, f1 a Content-Length that is not
// a number.
import cx
import net
import sync.stdatomic
import time

@[heap]
struct SbSrv {
mut:
	listener &net.TcpListener
	port     int
	accepts  u64 // stdatomic
	requests u64 // stdatomic
	stopping u64 // stdatomic: set by stop()
	resps    []string
	loop     thread
}

// sb_pool_clear — test isolation: every row's stub listens on 127.0.0.1:0 and
// the client pool is process-global and keyed by origin, so a row whose stub
// gets a port an earlier row used (Linux recycles a freed port) would be served
// on the earlier row's live pooled connection. Each stub start closes and drops
// every idle pooled connection first. Test only.
fn sb_pool_clear() {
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

fn sb_srv_start(resps []string) &SbSrv {
	sb_pool_clear()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	addr := listener.addr() or { panic('addr: ${err.msg()}') }
	mut s := &SbSrv{
		listener: listener
		port:     addr.port() or { panic('port') }
		resps:    resps
	}
	s.loop = spawn sb_srv_loop(mut s)
	return s
}

// stop — the accept thread is gone BEFORE the listener fd is closed, as
// FiSrv.stop in http_fault_inject_test.v
// (https://github.com/cx-home/cx-core-code/issues/340): closing first let a
// thread parked in accept wake after the fd NUMBER was the next stub's
// listener and answer that stub's client. Flag, wake with one dial the loop
// drops, join, then close.
fn (mut s SbSrv) stop() {
	stdatomic.store_u64(&s.stopping, 1)
	mut wake := net.dial_tcp('127.0.0.1:${s.port}') or { panic('sb stop: wake dial: ${err.msg()}') }
	wake.close() or {}
	s.loop.wait()
	s.listener.close() or {}
}

fn sb_srv_loop(mut s SbSrv) {
	for {
		mut conn := s.listener.accept() or { return }
		if stdatomic.load_u64(&s.stopping) != 0 {
			conn.close() or {}
			return
		}
		stdatomic.add_u64(&s.accepts, 1)
		spawn sb_srv_conn(mut s, mut conn)
	}
}

fn sb_srv_conn(mut s SbSrv, mut conn net.TcpConn) {
	for i in 0 .. s.resps.len {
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
		conn.write_string(s.resps[i]) or {}
	}
	conn.close() or {}
}

fn sb_get(mut s SbSrv, method string) cx.Node {
	return http_do_single(method, 'http://127.0.0.1:${s.port}/x', [][]string{}, []u8{}, HttpReqOpts{})
}

fn sb_one(resp string, method string) cx.Node {
	caps_set_all()
	mut s := sb_srv_start([resp])
	r := sb_get(mut s, method)
	s.stop()
	return r
}

fn sb_is_response(r cx.Node) bool {
	return r.is_element() && r.element_head().name == 'response'
}

// sb_err_ok — the row's node is an [err] whose code is CXER4536 and is not a
// response.
fn sb_err_ok(row string, r cx.Node) bool {
	ok := is_err_value(r) && err_code_of(r).ends_with('CXER4536') && !sb_is_response(r)
	eprintln('SB ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want err CXER4536, got ${sb_desc(r)}')
	return ok
}

// sb_resp_ok — the row's node is a response with this status and exactly these
// body bytes.
fn sb_resp_ok(row string, r cx.Node, status int, body string) bool {
	mut ok := sb_is_response(r) && !is_err_value(r) && http_response_status(r) == status
	if ok {
		ok = http_body_octets(r.element()) == body.bytes()
	}
	eprintln('SB ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want response ${status} body ${body.len} bytes, got ${sb_desc(r)}')
	return ok
}

fn sb_desc(r cx.Node) string {
	if is_err_value(r) {
		return 'err ${err_code_of(r)}'
	}
	if sb_is_response(r) {
		return 'response ${http_response_status(r)} body ${http_body_octets(r.element()).len} bytes'
	}
	return 'other node'
}

const sb_sixty = 'x'.repeat(60)

// ── a: Content-Length with fewer bytes than declared ──────────────────

fn test_sb_a1_content_length_short_then_close() {
	r := sb_one('HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${sb_sixty}',
		'GET')
	assert sb_err_ok('a1', r)
}

fn test_sb_a2_content_length_headers_only_then_close() {
	r := sb_one('HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n', 'GET')
	assert sb_err_ok('a2', r)
}

fn test_sb_a3_keepalive_second_response_cut_no_replay() {
	caps_set_all()
	mut s := sb_srv_start([
		'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello',
		'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: keep-alive\r\n\r\n${sb_sixty}',
	])
	r1 := sb_get(mut s, 'GET')
	first := sb_resp_ok('a3-first', r1, 200, 'hello')
	r2 := sb_get(mut s, 'GET')
	// let a replayed request (if any) reach the server before counting
	time.sleep(200 * time.millisecond)
	accepts := stdatomic.load_u64(&s.accepts)
	requests := stdatomic.load_u64(&s.requests)
	s.stop()
	second := sb_err_ok('a3', r2)
	eprintln('SB ROW a3-wire accepts ${accepts} requests ${requests} (want 1 and 2)')
	assert first, 'a3: the first keep-alive exchange must be a complete response'
	assert second
	assert accepts == 1, 'a3: one connection (server accepted ${accepts})'
	assert requests == 2, 'a3: two requests on the wire, no replay (server read ${requests})'
}

// ── b: chunked body cut or malformed ──────────────────────────────────

fn test_sb_b1_chunked_no_terminator_then_close() {
	r := sb_one('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n',
		'GET')
	assert sb_err_ok('b1', r)
}

fn test_sb_b2_chunked_data_without_crlf_then_close() {
	r := sb_one('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello',
		'GET')
	assert sb_err_ok('b2', r)
}

fn test_sb_b3_chunked_size_line_not_hex() {
	r := sb_one('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\nzz\r\nhello\r\n0\r\n\r\n',
		'GET')
	assert sb_err_ok('b3', r)
}

// ── c: complete framed controls ───────────────────────────────────────

fn test_sb_c1_content_length_complete() {
	r := sb_one('HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello', 'GET')
	assert sb_resp_ok('c1', r, 200, 'hello')
}

fn test_sb_c2_chunked_two_chunks_and_terminator() {
	r := sb_one('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n',
		'GET')
	assert sb_resp_ok('c2', r, 200, 'hello world')
}

fn test_sb_c3_chunked_with_extension() {
	r := sb_one('HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n5;ext=1\r\nhello\r\n0\r\n\r\n',
		'GET')
	assert sb_resp_ok('c3', r, 200, 'hello')
}

// ── d: no framing — the body is what arrived up to EOF ────────────────

fn test_sb_d1_no_framing_body_to_eof() {
	r := sb_one('HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nhello world', 'GET')
	assert sb_resp_ok('d1', r, 200, 'hello world')
}

// ── e: responses that never carry a body ──────────────────────────────

fn test_sb_e1_head_with_content_length_no_body() {
	r := sb_one('HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n', 'HEAD')
	assert sb_resp_ok('e1', r, 200, '')
}

fn test_sb_e2_204_no_body() {
	r := sb_one('HTTP/1.1 204 No Content\r\n\r\n', 'GET')
	assert sb_resp_ok('e2', r, 204, '')
}

fn test_sb_e3_304_with_content_length_no_body() {
	r := sb_one('HTTP/1.1 304 Not Modified\r\nContent-Length: 100\r\n\r\n', 'GET')
	assert sb_resp_ok('e3', r, 304, '')
}

// ── f: a Content-Length that is not a number ──────────────────────────

fn test_sb_f1_content_length_not_a_number() {
	r := sb_one('HTTP/1.1 200 OK\r\nContent-Length: abc\r\nConnection: close\r\n\r\nhello', 'GET')
	assert sb_err_ok('f1', r)
}
