module code

// http_accept_encoding_test.v — https://github.com/cx-home/cx-core-code/issues/381:
// http.md §4.4's auto-decompress (default true) decodes a gzip answer, but the
// client never ASKED for one: no request carried Accept-Encoding, so a server
// that compresses only on request (most SaaS APIs and CDNs) always answered
// uncompressed and the decode path never ran against it.
//
// Every row runs a cx program (eval_code, every capability granted) against a
// loopback stub that answers one canned response and records the request head.
//   a — a client's send under the default auto-decompress sends
//       Accept-Encoding: gzip
//   b — a one-shot get under the default does too
//   c — a caller's own Accept-Encoding header is sent unchanged, and alone
//   d — auto-decompress false adds no Accept-Encoding
//   e — a gzip answer to that request is decoded: body-text is the entity
//       and the response carries content-decoded=true
import compress.gzip
import net
import sync

struct AeSrv {
mut:
	tl      &net.TcpListener = unsafe { nil }
	port    int
	resp    []u8
	mu      &sync.Mutex = sync.new_mutex()
	heads   []string
	stopped bool
}

// ae_pool_clear — http_head_limits_test.v's hl_pool_clear: a recycled port is
// never served on an earlier row's pooled connection. Test only.
fn ae_pool_clear() {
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

fn ae_srv_start(resp []u8) &AeSrv {
	ae_pool_clear()
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	mut s := &AeSrv{
		tl:   l
		resp: resp
	}
	s.port = int((l.addr() or { panic('addr: ${err.msg()}') }).port() or { panic('port') })
	spawn ae_srv_loop(mut s)
	return s
}

fn (mut s AeSrv) stop() {
	s.stopped = true
	s.tl.close() or {}
}

// head — the first recorded request head ('' if none arrived).
fn (mut s AeSrv) head() string {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return if s.heads.len > 0 { s.heads[0] } else { '' }
}

fn ae_srv_loop(mut s AeSrv) {
	for {
		mut c := s.tl.accept() or { return }
		spawn ae_srv_conn(mut s, mut c)
	}
}

fn ae_srv_conn(mut s AeSrv, mut c net.TcpConn) {
	mut req := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := c.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
		req << tmp[..n]
		rs := req.bytestr()
		if i := rs.index('\r\n\r\n') {
			s.mu.lock()
			s.heads << rs[..i]
			s.mu.unlock()
			break
		}
	}
	c.write(s.resp) or {}
	c.close() or {}
}

fn ae_plain() []u8 {
	return 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'.bytes()
}

// ae_values — every Accept-Encoding header value in a request head, in order.
fn ae_values(head string) []string {
	mut out := []string{}
	for line in head.split('\r\n') {
		i := line.index(':') or { continue }
		if line[..i].trim_space().to_lower() == 'accept-encoding' {
			out << line[i + 1..].trim_space()
		}
	}
	return out
}

// ae_run — the program's answer: the err rendered whole, or what `tail`
// makes of the response $r.
fn ae_run(call string, tail string) string {
	caps_set_all()
	prog := "[?lib 'cx-stdlib/http-client' as=hc]\n[?let [= \$r ${call}] [?match \$r [case [err] \$r] [else ${tail}]]]"
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn ae_send(opts string, port int) string {
	return ae_run("[?let [= \$c [\$hc:client ${opts}]] [\$hc:send \$c [request method='GET' url='http://127.0.0.1:${port}/x']]]",
		'[\$hc:status \$r]')
}

fn ae_get(opts string, port int, tail string) string {
	return ae_run("[\$hc:get 'http://127.0.0.1:${port}/x' ${opts}]", tail)
}

fn test_a_send_asks_for_gzip_by_default() {
	mut s := ae_srv_start(ae_plain())
	defer {
		s.stop()
	}
	out := ae_send('{}', s.port)
	assert out == '200', 'a: send did not answer 200: ${out}'
	vals := ae_values(s.head())
	assert vals == ['gzip'], 'a: a send under the default auto-decompress sent Accept-Encoding ${vals} (want [gzip]); head:\n${s.head()}'
}

fn test_b_one_shot_get_asks_for_gzip_by_default() {
	mut s := ae_srv_start(ae_plain())
	defer {
		s.stop()
	}
	out := ae_get('{}', s.port, '[\$hc:status \$r]')
	assert out == '200', 'b: get did not answer 200: ${out}'
	vals := ae_values(s.head())
	assert vals == ['gzip'], 'b: a one-shot get under the default sent Accept-Encoding ${vals} (want [gzip]); head:\n${s.head()}'
}

fn test_c_a_callers_own_accept_encoding_is_sent_unchanged() {
	mut s := ae_srv_start(ae_plain())
	defer {
		s.stop()
	}
	out := ae_get("{headers: {Accept-Encoding: 'identity'}}", s.port, '[\$hc:status \$r]')
	assert out == '200', 'c: get did not answer 200: ${out}'
	vals := ae_values(s.head())
	assert vals == ['identity'], "c: the caller's Accept-Encoding identity reached the wire as ${vals}; head:\n${s.head()}"
}

fn test_d_auto_decompress_false_adds_no_accept_encoding() {
	mut s := ae_srv_start(ae_plain())
	defer {
		s.stop()
	}
	out := ae_send('{auto-decompress: false}', s.port)
	assert out == '200', 'd: send did not answer 200: ${out}'
	vals := ae_values(s.head())
	assert vals.len == 0, 'd: auto-decompress false still sent Accept-Encoding ${vals}; head:\n${s.head()}'
}

fn test_e_a_gzip_answer_to_the_request_is_decoded() {
	gz := gzip.compress('hello, gzip'.bytes()) or { panic('gzip: ${err.msg()}') }
	mut resp :=
		'HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: ${gz.len}\r\nConnection: close\r\n\r\n'.bytes()
	resp << gz
	mut s := ae_srv_start(resp)
	defer {
		s.stop()
	}
	out := ae_get('{}', s.port, '[\$hc:body-text \$r]')
	assert out.contains('hello, gzip'), 'e: the gzip answer was not decoded: ${out}'
	assert ae_values(s.head()) == ['gzip'], 'e: the request did not ask for gzip; head:\n${s.head()}'
	mut s2 := ae_srv_start(resp)
	defer {
		s2.stop()
	}
	out2 := ae_get('{}', s2.port, '\$r')
	assert out2.contains('content-decoded=true'), 'e: the decoded response carries no content-decoded=true: ${out2}'
}
