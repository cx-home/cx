module code

// http_client_opts_test.v — https://github.com/cx-home/cx-core-code/issues/370:
// the options a program gives `[$http-client:client {…}]` reach every request
// it sends. http.md §3.1: `client` pools connections "under shared config",
// and every key of its opts map is also a per-request override; §3.3: `send`
// issues a `[request]` through that client. The client kept no option of a
// map literal (not even `base-url`: it read attributes only), so `send`
// dropped timeout, proxy, tls, headers, user-agent, max-body-bytes and
// follow-redirects: a 1 s timeout waited out a 3 s stall, a private CA was
// never trusted, a proxy was never dialled.
//
// Every row runs a cx program (eval_code, every capability granted) against a
// loopback stub, plain or TLS, that records the head of each request it reads
// and answers with one canned response, optionally after a stall. Each option
// is read on the wire (the head the stub saw) or as its refusal.
//   a — timeout: 1s against a stub that holds its answer -> CXER4534 while
//       the stub still holds it (no wall-time bound: cx-core-code#470)
//   b — user-agent: the request carries User-Agent: raw/1
//   c — headers: the request carries the client's x-a: b
//   d — a [request]'s own header overrides the client's (x-a, User-Agent)
//   e — max-body-bytes: 10 against a 100-byte body -> CXER4530
//   f — follow-redirects: false answers the 302 itself
//   g — proxy: the request reaches the proxy in absolute form
//   h — tls: a private CA (the stub's self-signed cert) is trusted
//   i — the one-shot get reads user-agent too (it was in every key list and
//       consumed nowhere)
//   j — base-url given in the map resolves a relative url= (the client read
//       base-url only from attributes, so a {base-url: …} map was dropped too)
//   k — a relative base-url is refused at client, CXER4525 (§3.1)
import net
import net.mbedtls
import sync
import time

const co_cert = '-----BEGIN CERTIFICATE-----
MIIDzjCCAragAwIBAgIURITvxrUu/bAvvq7QGmqJfD4cs7UwDQYJKoZIhvcNAQEL
BQAwTzELMAkGA1UEBhMCVVMxEzARBgNVBAgMCkNhbGlmb3JuaWExFzAVBgNVBAoM
DmN4IGNvbmZvcm1hbmNlMRIwEAYDVQQDDAlsb2NhbGhvc3QwIBcNMjYwOTExMDcy
ODI4WhgPMjA3NjA4MjkwNzI4MjhaME8xCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApD
YWxpZm9ybmlhMRcwFQYDVQQKDA5jeCBjb25mb3JtYW5jZTESMBAGA1UEAwwJbG9j
YWxob3N0MIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIBCgKCAQEArrj6xT6QL6/y
0OABBrXO9iiOehaileFksnuMm3x4f3uqOQAG+3zb4cmoLAP40So8dp6+9nm4SaF4
RybSShe89QSoa2H26zj3PmrgrO8g9V69FCmhltvzZzFHiOFDLa59jqlkfiCPdzNW
zJxPEPOQ4XnQ1GvpaZOXyS09GDkVSo5vRZblkaXLuOde27WBvexw7uH/6kaXgn4P
lKT+YOtPCGqXv665UZTVveJ7b14PzWbULXGzRkJ+BCQahrNIXmu4nObiyJj5Aa1G
ZVFuuApbSty/2U223gs3CVEB89lCGTI19CdbXM2cmysze8wG6aOR2J5AJCMuYNKL
rD6QgAprewIDAQABo4GfMIGcMB0GA1UdDgQWBBRlv40cMq/INMF0hN3ACTnht0U2
XTAfBgNVHSMEGDAWgBRlv40cMq/INMF0hN3ACTnht0U2XTAPBgNVHRMBAf8EBTAD
AQH/MA4GA1UdDwEB/wQEAwICpDAdBgNVHSUEFjAUBggrBgEFBQcDAQYIKwYBBQUH
AwIwGgYDVR0RBBMwEYIJbG9jYWxob3N0hwR/AAABMA0GCSqGSIb3DQEBCwUAA4IB
AQAe7isFtrqfKJsKkrNM/xjPibViM/QhuOSi4nphSQ6R4xNBbXKiEKyIeqJBpdxf
J/V5TyCRHuJta9byKYlARoVigMCWgZHpZlvJMP/2GnU2asFKK3obYwcRDdAECmqC
QWqufVEm0F0Fm5pRir6h9gMfdc/Rr2cRgFAUB3GycfaP223Nbjh/wV/bXObkatx1
wBJHVM6cvuqqQoX8Qiax5L92Wln7k9vWQaTUqOSGemA0GRHcVM6ZbIHzjpS7fhV4
Q0alPB8cfUHCvffdcdTe/dTY93CFjYsSnSigrBFccawRUtBzVvNXpCVI0enlN3mv
g0Nh55w51p5ImOb51Bpm85dd
-----END CERTIFICATE-----
'

const co_key = '-----BEGIN PRIVATE KEY-----
MIIEvwIBADANBgkqhkiG9w0BAQEFAASCBKkwggSlAgEAAoIBAQCuuPrFPpAvr/LQ
4AEGtc72KI56FqKV4WSye4ybfHh/e6o5AAb7fNvhyagsA/jRKjx2nr72ebhJoXhH
JtJKF7z1BKhrYfbrOPc+auCs7yD1Xr0UKaGW2/NnMUeI4UMtrn2OqWR+II93M1bM
nE8Q85DhedDUa+lpk5fJLT0YORVKjm9FluWRpcu4517btYG97HDu4f/qRpeCfg+U
pP5g608Iape/rrlRlNW94ntvXg/NZtQtcbNGQn4EJBqGs0hea7ic5uLImPkBrUZl
UW64CltK3L/ZTbbeCzcJUQHz2UIZMjX0J1tczZybKzN7zAbpo5HYnkAkIy5g0ous
PpCACmt7AgMBAAECggEAGr7WJDtfdu1IDhE8Fvrdo3Cx3p54ZNkLwQaIj4SOLXWQ
qQkICJckUXu88n/pJpuAhefm83POcfb1om6e4higJCGCZm2ojnk536QcoFw6f1Tx
PJTi12Tz7Wftu1ZAIk4DikMDzwrM60JAlzGWKNIf62PqQ5oBMNgW9ASoxXx3deH2
oRihkQ7HdB72y2cFmQlXELEncgcPdScXi86gXpuWfs5gM6bTUlSCLf8X/8IZtrdU
Mdlt2/hy6Vy9szb15n2sHUEyiFe97pAnup6K/Nr7fZWQLCkRgQ+U/2Pu3zk8GaSR
OMZFWgG3FsRTCzPFLkOeittujg0jIW+C4AoGPQTKAQKBgQDsQOm+ZyLKi8OPidDq
iESX25o34d28WM+A3YcVDNt7R8wjHU0lh8vHPdKmfFqsEO9F/bxsP6hVIC+HvXui
csOEiXDe8VSq0KMnUaNfmrj3Lb1784UYqEpGDUpOyQZpAdgvJpzVmlIp3IxcCcHN
5kehvgymbfkxHZqavMjfECg8sQKBgQC9U37yqEHeZbqZkaR2i2ykjsiYLmtEmWMb
gKgDHxY6yRGeowS3fAKCzMncU+3qqAaWhrw50paDfEH4Cz3yvqdSAsog/pvtrGSa
G0cGqGTGs8FqO7KhN8R2HUdBLD/7UH7nbqA1uiLSEZ7/4Ov/zNTfz5i1pE8dJVh+
n+vwIm9F6wKBgQCF6hWUU6mo3agwCJJfHnajDVtRKboiNMUJ6ofTKsKOEphnnwhH
qb2cZjKtI/fRaJf4OGdBhKPJ/MB0VLdr0Vl6Gt3bwTeYy0Jv2xqb6nvFwCuTwulC
nMHdC1N/bPsxMlZ0A5MKkLrZ96Wn1fAA4fLgf3V0MQn7CSjFZRUHO4VTQQKBgQCO
FzY1pDYbVbogO4B1P9q//jFqlZwIFh6dq4dtIE2svO8uYibOFpJD3LK7W3o6HPUk
z+ZAd15jPES+hqFtp80n7dQJw0z/qdyvFD3QL13DC3Hj6v37pUEbbInnzfAPC7DS
vOIcsKAljPgKDqLQjshNWR7BZJnDxB2QmzGWPiHJFQKBgQC0piJBueIrCI1fS/2n
x394zQmxSlSALSmG3RBwB+oGPIPVWAu6aPeCSeY7ePNQoJCmroQA9TAeWbdhByzu
DBYznmeB4vdM3iX6O9mZtszilnnHd6upre+aK4s32k3U+IhJkIszZNNEkPJrKKgS
zdGKXN+sDlSQdAKOCjtgnUWPyA==
-----END PRIVATE KEY-----
'

struct CoSrv {
mut:
	tls      bool
	tl       &net.TcpListener     = unsafe { nil }
	sl       &mbedtls.SSLListener = unsafe { nil }
	port     int
	resp     string
	stall_ms int
	released bool // the test let a stalled answer go
	answered bool // a stalled answer was written
	mu       &sync.Mutex = sync.new_mutex()
	heads    []string
	stopped  bool
}

// co_pool_clear — the stub isolation of http_cut_body_test.v (cb_pool_clear):
// every stub start drops each idle pooled connection, so a recycled port is
// never served on an earlier row's pooled connection. Test only.
fn co_pool_clear() {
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

fn co_srv_start(tls bool, resp string, stall_ms int) &CoSrv {
	co_pool_clear()
	mut s := &CoSrv{
		tls:      tls
		resp:     resp
		stall_ms: stall_ms
	}
	if tls {
		mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
			cert:                   co_cert
			cert_key:               co_key
			in_memory_verification: true
		}) or { panic('listen tls: ${err}') }
		s.sl = l
		s.port = int((l.addr() or { panic('addr: ${err}') }).port() or { panic('port') })
	} else {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
		s.tl = l
		s.port = int((l.addr() or { panic('addr: ${err.msg()}') }).port() or { panic('port') })
	}
	spawn co_srv_loop(mut s)
	return s
}

// stop — the loop is left running on a closed listener (its accept fails and
// it returns); the rows never reuse a stub.
fn (mut s CoSrv) stop() {
	s.stopped = true
	if s.tls {
		s.sl.shutdown() or {}
	} else {
		s.tl.close() or {}
	}
}

fn (mut s CoSrv) seen() []string {
	s.mu.lock()
	defer {
		s.mu.unlock()
	}
	return s.heads.clone()
}

fn co_srv_loop(mut s CoSrv) {
	for {
		if s.tls {
			mut c := s.sl.accept() or {
				if s.stopped {
					return
				}
				time.sleep(5 * time.millisecond)
				continue
			}
			spawn co_srv_tls_conn(mut s, mut c)
		} else {
			mut c := s.tl.accept() or { return }
			spawn co_srv_tcp_conn(mut s, mut c)
		}
	}
}

// co_record — records the head read so far once its CRLFCRLF arrived (lowercased:
// header names are case-insensitive); false while it has not.
fn co_record(mut s CoSrv, req []u8) bool {
	t := req.bytestr()
	if !t.contains('\r\n\r\n') {
		return false
	}
	s.mu.lock()
	s.heads << t.all_before('\r\n\r\n').to_lower()
	s.mu.unlock()
	return true
}

fn co_srv_tcp_conn(mut s CoSrv, mut c net.TcpConn) {
	mut req := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := c.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
		req << tmp[..n]
		if co_record(mut s, req) {
			break
		}
	}
	if s.stall_ms > 0 {
		// held until the test releases it, at most stall_ms
		t0 := time.now()
		for time.since(t0).milliseconds() < s.stall_ms {
			s.mu.lock()
			rel := s.released
			s.mu.unlock()
			if rel {
				break
			}
			time.sleep(5 * time.millisecond)
		}
		s.mu.lock()
		s.answered = true
		s.mu.unlock()
	}
	c.write_string(s.resp) or {}
	c.close() or {}
}

// held — releases a stalled answer and says whether it had been written
// before the release (false: the stub still held it).
fn (mut s CoSrv) held() bool {
	s.mu.lock()
	was := s.answered
	s.released = true
	s.mu.unlock()
	return !was
}

fn co_srv_tls_conn(mut s CoSrv, mut c mbedtls.SSLConn) {
	mut req := []u8{}
	mut tmp := []u8{len: 4096}
	for {
		n := c.read(mut tmp) or { break }
		if n <= 0 {
			break
		}
		req << tmp[..n]
		if co_record(mut s, req) {
			break
		}
	}
	c.write_string(s.resp) or {}
	c.close_notify()
	c.shutdown() or {}
}

const co_ok = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'
const co_big = 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\n${'y'.repeat(100)}'
const co_moved = 'HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 0\r\nConnection: close\r\n\r\n'

// co_send — the program: a client built with `opts` (a cx map literal), then
// ONE send of `req`; the answer is the status, or
// the err's code.
fn co_send(opts string, req string) string {
	caps_set_all()
	prog := "[?lib 'cx-stdlib/http-client' as=hc]\n[?let [= \$c [\$hc:client ${opts}]] [= \$r [\$hc:send \$c ${req}]] [= \$x [\$hc:close \$c]] [?match \$r [case [err code=\$e] \$e] [else [\$hc:status \$r]]]]"
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn co_get_req(base string) string {
	return "[request method='GET' url='${base}/x']"
}

fn test_a_client_timeout_bounds_send() {
	// cx-core-code#470: the row read wall time (CXER4534 in under 2,500 ms
	// against a 3 s stall) and a loaded merge gate read 3,642 ms. It now reads
	// an order: the stub holds its answer until the send has returned (at most
	// 30 s), and the send must end with CXER4534 while the answer is still
	// held. A client that ignores its timeout waits out the hold and reads 200.
	mut s := co_srv_start(false, co_ok, 30000)
	defer {
		s.stop()
	}
	t0 := time.now()
	out := co_send('{timeout: 1s}', co_get_req('http://127.0.0.1:${s.port}'))
	ms := time.since(t0).milliseconds()
	held := s.held()
	assert out.contains('CXER4534') && held, 'a: a client timeout of 1 s did not end send while the stub held its answer: ${out} after ${ms} ms (held: ${held})'
}

fn test_b_client_user_agent_reaches_the_wire() {
	mut s := co_srv_start(false, co_ok, 0)
	defer {
		s.stop()
	}
	out := co_send("{user-agent: 'raw/1'}", co_get_req('http://127.0.0.1:${s.port}'))
	seen := s.seen()
	assert out == '200' && seen.len == 1 && seen[0].contains('\r\nuser-agent: raw/1'), 'b: the client user-agent is not on the request: ${out} ${seen}'
}

fn test_c_client_headers_reach_the_wire() {
	mut s := co_srv_start(false, co_ok, 0)
	defer {
		s.stop()
	}
	out := co_send("{headers: {x-a: 'b'}}", co_get_req('http://127.0.0.1:${s.port}'))
	seen := s.seen()
	assert out == '200' && seen.len == 1 && seen[0].contains('\r\nx-a: b'), 'c: the client headers are not on the request: ${out} ${seen}'
}

fn test_d_a_request_header_overrides_the_client_s() {
	mut s := co_srv_start(false, co_ok, 0)
	defer {
		s.stop()
	}
	out := co_send("{user-agent: 'raw/1', headers: {x-a: 'b'}}",
		"[request method='GET' url='http://127.0.0.1:${s.port}/x' [headers [header name='X-A' value='c'] [header name='User-Agent' value='req/2']]]")
	seen := s.seen()
	assert out == '200' && seen.len == 1, 'd: ${out} ${seen}'
	h := seen[0]
	assert h.contains('\r\nx-a: c') && !h.contains('\r\nx-a: b'), 'd: the request x-a did not override the client one: ${h}'
	assert h.count('\r\nuser-agent:') == 1 && h.contains('\r\nuser-agent: req/2'), 'd: the request user-agent did not override the client one: ${h}'
}

fn test_e_client_max_body_bytes_bounds_send() {
	mut s := co_srv_start(false, co_big, 0)
	defer {
		s.stop()
	}
	out := co_send('{max-body-bytes: 10}', co_get_req('http://127.0.0.1:${s.port}'))
	assert out.contains('CXER4530'), 'e: a 100-byte body passed a client max-body-bytes of 10: ${out}'
}

fn test_f_client_follow_redirects_false() {
	mut s := co_srv_start(false, co_moved, 0)
	defer {
		s.stop()
	}
	out := co_send('{follow-redirects: false}', co_get_req('http://127.0.0.1:${s.port}'))
	seen := s.seen()
	assert out == '302' && seen.len == 1, 'f: follow-redirects: false still followed the 302: ${out} ${seen.len} requests'
}

fn test_g_client_proxy_is_dialled() {
	// the proxy is the stub; the target (port 9 on 127.0.0.2, nothing listens)
	// is reached only through it
	mut px := co_srv_start(false, co_ok, 0)
	defer {
		px.stop()
	}
	out := co_send("{proxy: 'http://127.0.0.1:${px.port}'}", co_get_req('http://127.0.0.2:9'))
	seen := px.seen()
	assert out == '200' && seen.len == 1 && seen[0].starts_with('get http://127.0.0.2:9/x http/1.1'), 'g: the request did not go through the client proxy: ${out} ${seen}'
}

fn test_h_client_tls_private_ca_is_trusted() {
	mut s := co_srv_start(true, co_ok, 0)
	defer {
		s.stop()
	}
	out := co_send('{tls: {ca: """${co_cert}""", server-name: \'localhost\'}}',
		co_get_req('https://127.0.0.1:${s.port}'))
	assert out == '200', 'h: the client tls map (a private CA) was not used by send: ${out}'
}

fn test_i_one_shot_get_reads_user_agent() {
	mut s := co_srv_start(false, co_ok, 0)
	defer {
		s.stop()
	}
	caps_set_all()
	prog := "[?lib 'cx-stdlib/http-client' as=hc]\n[?let [= \$r [\$hc:get 'http://127.0.0.1:${s.port}/x' {user-agent: 'raw/1'}]] [?match \$r [case [err code=\$e] \$e] [else [\$hc:status \$r]]]]"
	out := (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
	seen := s.seen()
	assert out == '200' && seen.len == 1 && seen[0].contains('\r\nuser-agent: raw/1'), 'i: get dropped its user-agent opt: ${out} ${seen}'
}

fn test_j_client_base_url_from_the_map_resolves_a_relative_url() {
	mut s := co_srv_start(false, co_ok, 0)
	defer {
		s.stop()
	}
	out := co_send("{base-url: 'http://127.0.0.1:${s.port}'}", "[request method='GET' url='/x']")
	seen := s.seen()
	assert out == '200' && seen.len == 1 && seen[0].starts_with('get /x http/1.1'), 'j: the client base-url (a map entry) did not resolve the relative url=: ${out} ${seen}'
}

fn test_k_client_refuses_a_relative_base_url() {
	// §3.1: a relative base-url is CXER4525 at client, before any send
	caps_set_all()
	prog := "[?lib 'cx-stdlib/http-client' as=hc]\n[?match [\$hc:client {base-url: '/api'}] [case [err code=\$e] \$e] [else 'built']]"
	out := (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
	assert out.contains('CXER4525'), 'k: a relative base-url built a client: ${out}'
}
