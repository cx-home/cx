module code

// http_head_limits_test.v — https://github.com/cx-home/cx-core-code/issues/372:
// http.md §3.1's `raise-for-status`, `max-header-bytes` and `max-headers` are
// honoured, by a client's send and by a one-shot verb alike. All three were in
// every verb's closed key list (so accepted) and read by no code: a 404 under
// raise-for-status flowed as a value, and a response head of any size or
// header count was read whole.
//
// Every row runs a cx program (eval_code, every capability granted) against a
// loopback stub that answers one canned response and records the request.
//   a — raise-for-status through send: a 404 is CXER4533 carrying status=404
//       and the [response] (§2.4)
//   b — raise-for-status on a one-shot get: CXER4533
//   c — without it a 404 is a value (the §2.4 default, a guard)
//   d — max-headers 3 against 5 headers: CXER4531
//   e — max-header-bytes 100 against a ~300-byte head: CXER4531
//   f — the defaults: 101 headers is CXER4531, 100 headers is a 200
import net
import sync
import time

struct HlSrv {
mut:
	tl      &net.TcpListener = unsafe { nil }
	port    int
	resp    string
	mu      &sync.Mutex = sync.new_mutex()
	n       int
	stopped bool
}

// hl_pool_clear — http_cut_body_test.v's cb_pool_clear: a recycled port is
// never served on an earlier row's pooled connection. Test only.
fn hl_pool_clear() {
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

fn hl_srv_start(resp string) &HlSrv {
	hl_pool_clear()
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	mut s := &HlSrv{
		tl:   l
		resp: resp
	}
	s.port = int((l.addr() or { panic('addr: ${err.msg()}') }).port() or { panic('port') })
	spawn hl_srv_loop(mut s)
	return s
}

fn (mut s HlSrv) stop() {
	s.stopped = true
	s.tl.close() or {}
}

fn hl_srv_loop(mut s HlSrv) {
	for {
		mut c := s.tl.accept() or { return }
		spawn hl_srv_conn(mut s, mut c)
	}
}

fn hl_srv_conn(mut s HlSrv, mut c net.TcpConn) {
	mut req := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := c.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
		req << tmp[..n]
		if req.bytestr().contains('\r\n\r\n') {
			s.mu.lock()
			s.n++
			s.mu.unlock()
			break
		}
	}
	c.write_string(s.resp) or {}
	c.close() or {}
}

// hl_resp — a 200 with `extra` X-n headers besides Content-Length and
// Connection (so extra + 2 headers in all).
fn hl_resp(status string, extra int) string {
	mut h := 'HTTP/1.1 ${status}\r\nContent-Length: 2\r\nConnection: close\r\n'
	for i in 0 .. extra {
		h += 'X-${i}: v\r\n'
	}
	return h + '\r\nok'
}

// hl_run — the program's answer: the err rendered whole, or the status.
fn hl_run(call string) string {
	caps_set_all()
	prog := "[?lib 'cx-stdlib/http-client' as=hc]\n[?let [= \$r ${call}] [?match \$r [case [err] \$r] [else [\$hc:status \$r]]]]"
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn hl_send(opts string, port int) string {
	return hl_run("[?let [= \$c [\$hc:client ${opts}]] [\$hc:send \$c [request method='GET' url='http://127.0.0.1:${port}/x']]]")
}

fn hl_get(opts string, port int) string {
	return hl_run("[\$hc:get 'http://127.0.0.1:${port}/x' ${opts}]")
}

fn test_a_raise_for_status_through_send() {
	mut s := hl_srv_start(hl_resp('404 Not Found', 0))
	defer {
		s.stop()
	}
	out := hl_send('{raise-for-status: true}', s.port)
	assert out.contains('CXER4533') && out.contains('[response') && out.count('404') >= 2, 'a: a 404 under raise-for-status is not CXER4533 carrying the response: ${out}'
}

fn test_b_raise_for_status_on_a_one_shot_get() {
	mut s := hl_srv_start(hl_resp('404 Not Found', 0))
	defer {
		s.stop()
	}
	out := hl_get('{raise-for-status: true}', s.port)
	assert out.contains('CXER4533'), 'b: get ignored raise-for-status: ${out}'
}

fn test_c_without_raise_for_status_a_404_is_a_value() {
	mut s := hl_srv_start(hl_resp('404 Not Found', 0))
	defer {
		s.stop()
	}
	out := hl_get('{}', s.port)
	assert out == '404', 'c: a 404 is not a value by default: ${out}'
}

fn test_d_max_headers_bounds_the_count() {
	mut s := hl_srv_start(hl_resp('200 OK', 3))
	defer {
		s.stop()
	}
	out := hl_send('{max-headers: 3}', s.port)
	assert out.contains('CXER4531'), 'd: 5 headers passed max-headers 3: ${out}'
}

fn test_e_max_header_bytes_bounds_the_head() {
	mut s := hl_srv_start(hl_resp('200 OK', 30))
	defer {
		s.stop()
	}
	out := hl_get('{max-header-bytes: 100}', s.port)
	assert out.contains('CXER4531'), 'e: a ~300-byte head passed max-header-bytes 100: ${out}'
}

fn test_f_the_default_max_headers_is_100() {
	mut s := hl_srv_start(hl_resp('200 OK', 99))
	defer {
		s.stop()
	}
	out := hl_get('{}', s.port)
	assert out.contains('CXER4531'), 'f: 101 headers passed the default max-headers 100: ${out}'
	mut s2 := hl_srv_start(hl_resp('200 OK', 98))
	defer {
		s2.stop()
	}
	out2 := hl_get('{}', s2.port)
	assert out2 == '200', 'f: 100 headers were refused under the default max-headers 100: ${out2}'
}
