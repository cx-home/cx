module code

// http_big_body_test.v — https://github.com/cx-home/cx-platform-net/issues/33:
// reading a large response body is bounded by the socket, not by the client.
// The client read a 50 MB body on loopback in 10.5 s (~5 MB/s, CPU-bound;
// Python's urllib 0.54 s): after every 8 KB read the exchange loop copied the
// WHOLE buffer read so far to a string twice to ask "is it complete?" —
// quadratic in the body.
//
// Every row goes through http_do_single against a loopback stub that answers
// one request with a prebuilt response (head + body in one write) and keeps
// the connection open (a keep-alive server never sends EOF, so completeness
// comes from the framing). The bar is the issue's: each body read in under
// 1 s on loopback, bytes exact.
//   a — 50 MB body, Content-Length
//   b — 50 MB body, chunked (64 KiB chunks)
//   c — a 64 MiB body (the http client's response ceiling, connector.md §8's
//       largest admitted body), Content-Length
import cx
import net
import sync.stdatomic
import time

const bb_budget_ms = i64(1000)

struct BbSrv {
mut:
	listener &net.TcpListener
	port     int
	stopping u64 // stdatomic: set by stop()
	resp     []u8
	loop     thread
}

// bb_pool_clear — sb_pool_clear's isolation (http_short_body_test.v): every
// stub start closes and drops each idle pooled connection, so a recycled port
// is never served on an earlier row's pooled connection. Test only.
fn bb_pool_clear() {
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

fn bb_srv_start(resp []u8) &BbSrv {
	bb_pool_clear()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	addr := listener.addr() or { panic('addr: ${err.msg()}') }
	mut s := &BbSrv{
		listener: listener
		port:     addr.port() or { panic('port') }
		resp:     resp
	}
	s.loop = spawn bb_srv_loop(mut s)
	return s
}

// stop — SbSrv.stop's order (cx-core-code#340): flag, wake the accept with one
// dial, join, then close the listener.
fn (mut s BbSrv) stop() {
	stdatomic.store_u64(&s.stopping, 1)
	mut wake := net.dial_tcp('127.0.0.1:${s.port}') or { panic('bb stop: wake dial: ${err.msg()}') }
	wake.close() or {}
	s.loop.wait()
	s.listener.close() or {}
}

fn bb_srv_loop(mut s BbSrv) {
	for {
		mut conn := s.listener.accept() or { return }
		if stdatomic.load_u64(&s.stopping) != 0 {
			conn.close() or {}
			return
		}
		spawn bb_srv_conn(mut s, mut conn)
	}
}

// bb_srv_conn — read the request head, write the whole response, then hold the
// connection open until the client closes it (keep-alive: no EOF ends the body).
fn bb_srv_conn(mut s BbSrv, mut conn net.TcpConn) {
	mut req := []u8{}
	mut tmp := []u8{len: 4096}
	for {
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
	conn.write(s.resp) or {}
	for {
		n := conn.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
	}
	conn.close() or {}
}

// bb_body — n bytes of a repeating, position-dependent pattern (a dropped or
// doubled block shows up as a mismatch, not as an equal run of one byte).
fn bb_body(n int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(`a` + (i % 26) + (i / 65536) % 7)
	}
	return b
}

fn bb_content_length(body []u8) []u8 {
	mut r := 'HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: ${body.len}\r\n\r\n'.bytes()
	r << body
	return r
}

fn bb_chunked(body []u8, chunk int) []u8 {
	mut r := []u8{cap: body.len + body.len / chunk * 12 + 128}
	r << 'HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nTransfer-Encoding: chunked\r\n\r\n'.bytes()
	mut pos := 0
	for pos < body.len {
		end := if pos + chunk < body.len { pos + chunk } else { body.len }
		r << '${(end - pos):x}\r\n'.bytes()
		r << body[pos..end]
		r << '\r\n'.bytes()
		pos = end
	}
	r << '0\r\n\r\n'.bytes()
	return r
}

// bb_row — one GET through http_do_single; GREEN when the answer is a 200
// response whose body is exactly `body` and the read took under the budget.
fn bb_row(row string, resp []u8, body []u8) bool {
	caps_set_all()
	mut s := bb_srv_start(resp)
	t0 := time.ticks()
	r := http_do_single('GET', 'http://127.0.0.1:${s.port}/big', [][]string{}, []u8{},
		HttpReqOpts{
		timeout_ms: 120_000
	})
	ms := time.ticks() - t0
	s.stop()
	ok, desc := bb_check(r, body)
	fast := ms < bb_budget_ms
	eprintln('BB ROW ${row} ${if ok && fast { 'GREEN' } else { 'RED' }} want response 200 body ${body.len} bytes in < ${bb_budget_ms} ms, got ${desc} in ${ms} ms')
	return ok && fast
}

fn bb_check(r cx.Node, body []u8) (bool, string) {
	mut desc := 'other node'
	mut ok := false
	if is_err_value(r) {
		desc = 'err ${err_code_of(r)}'
	} else if r.is_element() && r.element_head().name == 'response' {
		got := http_body_octets(r.element())
		desc = 'response ${http_response_status(r)} body ${got.len} bytes'
		ok = http_response_status(r) == 200 && got.len == body.len && got == body
		if !ok && got.len == body.len {
			desc += ' (bytes differ)'
		}
	}
	return ok, desc
}

fn test_bb_a_50mb_content_length_under_1s() {
	body := bb_body(50 * 1000 * 1000)
	assert bb_row('a 50MB content-length', bb_content_length(body), body)
}

fn test_bb_b_50mb_chunked_under_1s() {
	body := bb_body(50 * 1000 * 1000)
	assert bb_row('b 50MB chunked', bb_chunked(body, 65536), body)
}

fn test_bb_c_64mib_ceiling_content_length_under_1s() {
	body := bb_body(64 * 1024 * 1024)
	assert bb_row('c 64MiB content-length', bb_content_length(body), body)
}
