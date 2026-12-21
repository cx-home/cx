module code

// http_get_body_copies_test.v — https://github.com/cx-home/cx-core-code/issues/380:
// a `$http:get` of a Content-Length body held ~3.2x the body before any decode
// (2.4x Python urllib's read of the same page). Two copies did it:
//   1. http_conn_exchange's read buffer was sized with ensure_cap, which rounds
//      up to the next power of two — a 49.3 MiB body took a 64 MiB buffer, and
//      a 20 MB body a 32 MiB one;
//   2. http_body_node malloc'd and memcpy'd the whole body into the bytes node
//      while the read buffer was still live — a second body-size block.
// The bar is the issue's: the get holds at most 1.3x the body (Python's read).
// Read here as the bytes the calling thread allocates during one get (the
// client's exchange runs on it; the stub's writes are on its own threads),
// which is what RSS pays for before the collector can free anything.
//   a — 20 MB body, Content-Length: allocated <= 1.3x the body, bytes exact
//   b — 20 MB body, chunked: bytes exact (growth is kept for chunked; control)
//   c — a body held by the response node survives the read buffer's release
//       and a collection: bytes exact after gc_collect
import cx
import net
import sync.stdatomic

const hg_bar_ratio = 1.3

// hg_fixed_bytes — what a get may allocate beyond its body: a request's fixed
// cost (two 64 KiB read buffers, the dial, the head and the response node),
// read at ~237 KB on a 20 MB body (pcore368-w1, 12-08). The body itself is
// allocated once.
const hg_fixed_bytes = u64(256 * 1024)

struct HgSrv {
mut:
	listener &net.TcpListener
	port     int
	stopping u64 // stdatomic: set by stop()
	resp     []u8
	loop     thread
}

// hg_pool_clear — bb_pool_clear's isolation (http_big_body_test.v). Test only.
fn hg_pool_clear() {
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

fn hg_srv_start(resp []u8) &HgSrv {
	hg_pool_clear()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	addr := listener.addr() or { panic('addr: ${err.msg()}') }
	mut s := &HgSrv{
		listener: listener
		port:     addr.port() or { panic('port') }
		resp:     resp
	}
	s.loop = spawn hg_srv_loop(mut s)
	return s
}

fn (mut s HgSrv) stop() {
	stdatomic.store_u64(&s.stopping, 1)
	mut wake := net.dial_tcp('127.0.0.1:${s.port}') or { panic('hg stop: wake dial: ${err.msg()}') }
	wake.close() or {}
	s.loop.wait()
	s.listener.close() or {}
}

fn hg_srv_loop(mut s HgSrv) {
	for {
		mut conn := s.listener.accept() or { return }
		if stdatomic.load_u64(&s.stopping) != 0 {
			conn.close() or {}
			return
		}
		spawn hg_srv_conn(mut s, mut conn)
	}
}

// hg_srv_conn — read the request head, write the whole response, hold the
// connection open until the client closes it (keep-alive: framing ends it).
fn hg_srv_conn(mut s HgSrv, mut conn net.TcpConn) {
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

fn hg_body(n int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(`a` + (i % 26) + (i / 65536) % 7)
	}
	return b
}

fn hg_content_length(body []u8) []u8 {
	mut r := 'HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: ${body.len}\r\n\r\n'.bytes()
	r << body
	return r
}

fn hg_chunked(body []u8, chunk int) []u8 {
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

// hg_get — one GET through http_do_single; answers the response node and the
// bytes the calling thread allocated during it.
fn hg_get(resp []u8) (cx.Node, u64) {
	caps_set_all()
	mut s := hg_srv_start(resp)
	a0 := gc_thread_allocated()
	r := http_do_single('GET', 'http://127.0.0.1:${s.port}/big', [][]string{}, []u8{},
		HttpReqOpts{
		timeout_ms: 120_000
	})
	a1 := gc_thread_allocated()
	s.stop()
	return r, a1 - a0
}

fn hg_body_ok(r cx.Node, body []u8) (bool, string) {
	if is_err_value(r) {
		return false, 'err ${err_code_of(r)}'
	}
	if !(r.is_element() && r.element_head().name == 'response') {
		return false, 'other node'
	}
	got := http_body_octets(r.element())
	ok := http_response_status(r) == 200 && got.len == body.len && got == body
	return ok, 'response ${http_response_status(r)} body ${got.len} bytes${if !ok
		&& got.len == body.len { ' (bytes differ)' } else { '' }}'
}

fn test_hg_a_content_length_get_allocates_at_most_1_3x_the_body() {
	body := hg_body(20 * 1000 * 1000)
	resp := hg_content_length(body)
	r, alloc := hg_get(resp)
	ok, desc := hg_body_ok(r, body)
	ratio := f64(alloc) / f64(body.len)
	once := alloc <= u64(body.len) + hg_fixed_bytes
	green := ok && ratio <= hg_bar_ratio && once
	eprintln('HG ROW a ${if green { 'GREEN' } else { 'RED' }} want a 200 body of ${body.len} bytes, <= ${hg_bar_ratio}x and <= body + ${hg_fixed_bytes} B allocated, got ${desc}, ${alloc} bytes allocated = ${ratio:.2f}x (body + ${i64(alloc) - i64(body.len)} B)')
	assert ok
	assert ratio <= hg_bar_ratio
	assert once, 'the get allocated ${alloc} B for a ${body.len} B body: more than the body once + ${hg_fixed_bytes} B'
}

fn test_hg_b_chunked_get_bytes_exact() {
	body := hg_body(20 * 1000 * 1000)
	r, alloc := hg_get(hg_chunked(body, 65536))
	ok, desc := hg_body_ok(r, body)
	eprintln('HG ROW b ${if ok { 'GREEN' } else { 'RED' }} want a 200 body of ${body.len} bytes, got ${desc}, ${alloc} bytes allocated = ${f64(alloc) / f64(body.len):.2f}x')
	assert ok
}

fn test_hg_c_body_survives_a_collection() {
	body := hg_body(3 * 1000 * 1000 + 17)
	r, _ := hg_get(hg_content_length(body))
	gc_collect()
	// churn: blocks the freed read buffer would be reused for, if the body
	// were not keeping it alive
	mut junk := [][]u8{}
	for _ in 0 .. 8 {
		junk << []u8{len: 1 << 20, init: 0x5a}
	}
	gc_collect()
	ok, desc := hg_body_ok(r, body)
	eprintln('HG ROW c ${if ok { 'GREEN' } else { 'RED' }} want the body exact after two collections, got ${desc} (${junk.len} churn blocks)')
	assert ok
}
