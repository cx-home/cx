module main

import net
import os
import testenv
import time

// cx-platform-net#12: `$http:serve` decides a connection's persistence by the
// request (http.md §7 note 8, "keep-alive defaults off per the RFC"; RFC 9112
// §9.3). It used to keep every connection open after every response:
// an HTTP/1.0 request without keep-alive and an HTTP/1.1 `Connection: close`
// both held the socket until the idle timeout, and an HTTP/1.0 keep-alive
// answer did not say `Connection: keep-alive`, so an HTTP/1.0 client (ab)
// waited on every request.

fn cc_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 27700 + 2 * int(salt)
}

fn cc_program(port int) string {
	return "[?lib 'cx-platform/http' as=http]
[?def answer (\$request) [response status=200 [body 'ok']]]
[?def closing (\$request) [response status=200 [headers [header name='Connection' value='close']] [body 'bye']]]
[\$http:serve 'tcp://127.0.0.1:${port + 1}' \$closing {block: false}]
[\$http:serve 'tcp://127.0.0.1:${port}' \$answer {block: true}]
"
}

fn C.recv(int, voidptr, usize, int) isize

fn C.send(int, voidptr, usize, int) isize

struct CcRead {
	data   string
	closed bool // the server closed (EOF) before the timeout
}

// cc_read collects what arrives on the non-blocking socket `fd` until the peer
// closes or `timeout` lapses.
fn cc_read(fd int, timeout time.Duration) CcRead {
	mut buf := []u8{len: 4096}
	mut got := []u8{}
	deadline := time.now().add(timeout)
	for time.now() < deadline {
		n := C.recv(fd, buf.data, usize(buf.len), 0)
		if n > 0 {
			got << buf[..int(n)]
			continue
		}
		if n == 0 {
			return CcRead{got.bytestr(), true}
		}
		time.sleep(5 * time.millisecond)
	}
	return CcRead{got.bytestr(), false}
}

fn cc_has_header(resp string, line string) bool {
	head := resp.all_before('\r\n\r\n').to_lower()
	return head.split('\r\n').any(it == line.to_lower())
}

fn cc_dial(port int) &net.TcpConn {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	c.set_blocking(false) or {}
	return c
}

fn test_a_serve_closes_or_keeps_by_the_request() {
	dir := os.join_path(os.temp_dir(), 'cx-conn-close-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	port := cc_pick_port()
	prog := os.join_path(dir, 'cc.cx')
	os.write_file(prog, cc_program(port)) or { panic(err) }
	out := os.join_path(dir, 'cc.out')
	res := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} > ${out} 2>&1 & echo $!')
	assert res.exit_code == 0
	pid := res.output.trim_space()
	defer {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
	budget := int(testenv.readiness_budget_ms()) + 10000
	mut up := false
	for _ in 0 .. budget / 50 {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		c.close() or {}
		up = true
		break
	}
	assert up, 'the server did not come up: ${os.read_file(out) or { '' }}'
	log := fn [out] () string {
		return os.read_file(out) or { '' }
	}

	// (1) HTTP/1.0 without keep-alive: answered, then closed by the server
	// (well before the idle timeout), and the answer says so.
	{
		mut c := cc_dial(port)
		req := 'GET / HTTP/1.0\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 3 * time.second)
		c.close() or {}
		assert r.data.starts_with('HTTP/1.1 200'), 'HTTP/1.0: ${r.data} ${log()}'
		assert r.data.ends_with('ok')
		assert r.closed, 'HTTP/1.0 without keep-alive: the connection stayed open'
		assert cc_has_header(r.data, 'Connection: close'), r.data
	}
	// (2) HTTP/1.1 with Connection: close: the same.
	{
		mut c := cc_dial(port)
		req := 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 3 * time.second)
		c.close() or {}
		assert r.data.starts_with('HTTP/1.1 200'), 'Connection: close: ${r.data}'
		assert r.closed, 'HTTP/1.1 Connection: close: the connection stayed open'
		assert cc_has_header(r.data, 'Connection: close'), r.data
	}
	// (3) HTTP/1.0 with keep-alive: the answer says keep-alive, the connection
	// stays open and answers a second request.
	{
		mut c := cc_dial(port)
		req := 'GET / HTTP/1.0\r\nConnection: Keep-Alive\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 1 * time.second)
		assert r.data.starts_with('HTTP/1.1 200'), 'HTTP/1.0 keep-alive: ${r.data}'
		assert !r.closed, 'HTTP/1.0 keep-alive: the server closed'
		assert cc_has_header(r.data, 'Connection: keep-alive'), r.data
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r2 := cc_read(c.sock.handle, 1 * time.second)
		c.close() or {}
		assert r2.data.starts_with('HTTP/1.1 200'), 'HTTP/1.0 keep-alive, second: ${r2.data}'
	}
	// (4) HTTP/1.1 default: persistent, no Connection header needed.
	{
		mut c := cc_dial(port)
		req := 'GET / HTTP/1.1\r\nHost: x\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 1 * time.second)
		assert r.data.starts_with('HTTP/1.1 200')
		assert !r.closed, 'HTTP/1.1 default: the server closed'
		assert !cc_has_header(r.data, 'Connection: close'), r.data
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r2 := cc_read(c.sock.handle, 1 * time.second)
		c.close() or {}
		assert r2.data.starts_with('HTTP/1.1 200')
	}
	// (5) a handler's own Connection: close closes the connection too.
	{
		mut c := cc_dial(port + 1)
		req := 'GET /bye HTTP/1.1\r\nHost: x\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 3 * time.second)
		c.close() or {}
		assert r.data.starts_with('HTTP/1.1 200'), 'handler close: ${r.data} ${log()}'
		assert r.data.ends_with('bye')
		assert r.closed, "the handler's Connection: close left the connection open"
	}
	// (6) cx-platform-net#23: requests pipelined in ONE write (RFC 9112 §9.3.2)
	// — a GET, a Content-Length POST, a chunked POST, then a GET with
	// Connection: close — are each answered, in order, then the connection
	// closes. The old read path answered the first and dropped the rest of the
	// read: the client waited out its timeout.
	{
		mut c := cc_dial(port)
		req := 'GET / HTTP/1.1\r\nHost: x\r\n\r\n' +
			'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 7\r\n\r\n{"a":1}' +
			'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n' +
			'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 5 * time.second)
		c.close() or {}
		assert r.data.count('HTTP/1.1 200') == 4, 'pipelined: ${r.data.count('HTTP/1.1 200')} of 4 answered: `${r.data}` ${log()}'
		assert r.closed, 'pipelined: the closing request left the connection open'
	}
	// (7) bytes after a Connection: close request are not read as another
	// request: one answer, then the close.
	{
		mut c := cc_dial(port)
		req := 'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\nGET / HTTP/1.1\r\nHost: x\r\n\r\n'
		assert C.send(c.sock.handle, req.str, req.len, 0) == req.len
		r := cc_read(c.sock.handle, 3 * time.second)
		c.close() or {}
		assert r.data.count('HTTP/1.1 200') == 1, 'after close: `${r.data}`'
		assert r.closed, 'after close: the connection stayed open'
	}
}
