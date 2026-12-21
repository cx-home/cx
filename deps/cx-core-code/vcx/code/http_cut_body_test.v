module code

// http_cut_body_test.v — https://github.com/cx-home/cx-core-code/issues/332:
// a response that is not complete when the connection is reset, or when a TLS
// connection closes with no close_notify, is an [err] CXER4508, never a
// [response]; the request is not sent again. A clean end (a plain FIN, a TLS
// close_notify) still ends an unframed body.
//
// Every row goes through http_do_single against a loopback stub (the sb_srv
// shape of http_short_body_test.v, plain or TLS) that answers the i-th request
// on a connection with resps[i] and then, 50 ms later (the client has read the
// bytes and is blocked in its next read), ends the connection one way:
//   fin      — plain: close (FIN); TLS: the socket closed with NO close_notify
//   reset    — SO_LINGER {on, 0}, then the socket handle closed (RST)
//   notify   — TLS: close_notify(), then the socket closed
//   netclose — TLS: the conn registered as a cx net handle and closed through
//              net_close_id (the close of every cx TLS stream handle)
// It counts accepted connections and requests read.
//
// a* plain cut by a reset, b* https cut, c* clean-end controls, d* a pooled
// connection whose second response is cut (no replay).
//
// The certificate is the http_tls_client_cert_test.v fixture (issued to
// localhost, self-signed; server identity and trust anchor).
import cx
import net
import os
import net.mbedtls
import sync.stdatomic
import time

const cb_cert = '-----BEGIN CERTIFICATE-----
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
const cb_key = '-----BEGIN PRIVATE KEY-----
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

// cb_reset — SO_LINGER {on, 0} then close: the peer gets an RST, not a FIN.
// struct linger is {int l_onoff; int l_linger;} on darwin and linux.
fn cb_reset(handle int) {
	lg := [i32(1), i32(0)]!
	C.setsockopt(i32(handle), i32(C.SOL_SOCKET), i32(C.SO_LINGER), voidptr(&lg[0]), u32(8))
	net.close(handle) or {}
}

@[heap]
struct CbSrv {
mut:
	tls      bool
	tl       &net.TcpListener     = unsafe { nil }
	sl       &mbedtls.SSLListener = unsafe { nil }
	port     int
	accepts  u64 // stdatomic
	requests u64 // stdatomic
	stopped  bool
	resps    []string
	end      string
	wait_ms  int = 50 // between the last write and the end
	loop     thread
}

struct CbConn {
mut:
	tcp &net.TcpConn     = unsafe { nil }
	ssl &mbedtls.SSLConn = unsafe { nil }
}

fn (mut c CbConn) read(mut b []u8) !int {
	if c.ssl != unsafe { nil } {
		return c.ssl.read(mut b)!
	}
	return c.tcp.read(mut b)!
}

fn (mut c CbConn) write_string(s string) {
	if c.ssl != unsafe { nil } {
		c.ssl.write_string(s) or {}
		return
	}
	c.tcp.write_string(s) or {}
}

fn (mut c CbConn) finish(how string) {
	if c.ssl != unsafe { nil } {
		match how {
			'reset' {
				cb_reset(c.ssl.handle)
			}
			'notify' {
				c.ssl.close_notify()
				c.ssl.shutdown() or {}
			}
			'netclose' {
				id := net_register(&NetHandle{
					kind:      'socket'
					transport: 'tls'
					state:     'open'
					is_open:   true
					secure:    true
					ssl:       c.ssl
				})
				net_close_id(id)
			}
			else {
				// 'fin': SSLConn.shutdown frees the session and closes the
				// socket; it sends no close_notify
				c.ssl.shutdown() or {}
			}
		}
		return
	}
	if how == 'reset' {
		cb_reset(c.tcp.sock.handle)
		return
	}
	c.tcp.close() or {}
}

// cb_pool_clear — test isolation: every row's stub listens on 127.0.0.1:0 and
// the client pool is process-global and keyed by origin, so a row whose stub
// gets a port an earlier row used (Linux recycles a freed port) would be served
// on the earlier row's live pooled connection. Each stub start closes and drops
// every idle pooled connection first. Test only.
fn cb_pool_clear() {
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

fn cb_srv_start(tls bool, resps []string, end string) &CbSrv {
	cb_pool_clear()
	mut s := &CbSrv{
		tls:   tls
		resps: resps
		end:   end
	}
	if tls {
		mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
			cert:                   cb_cert
			cert_key:               cb_key
			in_memory_verification: true
		}) or { panic('listen tls: ${err}') }
		s.sl = l
		s.port = int((l.addr() or { panic('addr: ${err}') }).port() or { panic('port') })
	} else {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
		s.tl = l
		s.port = int((l.addr() or { panic('addr: ${err.msg()}') }).port() or { panic('port') })
	}
	s.loop = spawn cb_srv_loop(mut s)
	return s
}

fn cb_srv_loop(mut s CbSrv) {
	for {
		mut c := CbConn{}
		if s.tls {
			c.ssl = s.sl.accept() or {
				if s.stopped {
					return
				}
				time.sleep(5 * time.millisecond)
				continue
			}
		} else {
			c.tcp = s.tl.accept() or { return }
		}
		if s.stopped {
			c.finish('fin')
			return
		}
		stdatomic.add_u64(&s.accepts, 1)
		spawn cb_srv_conn(mut s, c)
	}
}

fn cb_srv_conn(mut s CbSrv, c_ CbConn) {
	mut c := c_
	for i in 0 .. s.resps.len {
		mut req := []u8{}
		for {
			mut tmp := []u8{len: 4096}
			n := c.read(mut tmp) or {
				c.finish('fin')
				return
			}
			if n <= 0 {
				c.finish('fin')
				return
			}
			req << tmp[..n]
			if req.bytestr().contains('\r\n\r\n') {
				break
			}
		}
		stdatomic.add_u64(&s.requests, 1)
		c.write_string(s.resps[i])
	}
	if s.wait_ms > 0 {
		time.sleep(s.wait_ms * time.millisecond)
	}
	c.finish(s.end)
}

// cb_stop — the accept thread is gone BEFORE the listener fd is closed, as
// FiSrv.stop in http_fault_inject_test.v
// (https://github.com/cx-home/cx-core-code/issues/340): closing first let a
// thread parked in accept wake after the fd NUMBER was the next stub's
// listener and answer that stub's client. Flag, wake with one plain dial (a
// tls loop sees its handshake fail, a tcp loop drops it), join, then close.
fn cb_stop(mut s CbSrv) {
	s.stopped = true
	mut wake := net.dial_tcp('127.0.0.1:${s.port}') or { panic('cb stop: wake dial: ${err.msg()}') }
	wake.close() or {}
	s.loop.wait()
	if s.tls {
		s.sl.shutdown() or {}
	} else {
		s.tl.close() or {}
	}
}

fn cb_get(s &CbSrv) cx.Node {
	scheme := if s.tls { 'https' } else { 'http' }
	return http_do_single('GET', '${scheme}://127.0.0.1:${s.port}/x', [][]string{}, []u8{},
		HttpReqOpts{
		tls:        NetTlsClientOpts{
			ca:          cb_cert
			server_name: 'localhost'
		}
		timeout_ms: 10_000
	})
}

fn cb_one(tls bool, resp string, end string) cx.Node {
	caps_set_all()
	mut s := cb_srv_start(tls, [resp], end)
	r := cb_get(s)
	cb_stop(mut s)
	return r
}

fn cb_is_response(r cx.Node) bool {
	return r.is_element() && r.element_head().name == 'response'
}

fn cb_desc(r cx.Node) string {
	if is_err_value(r) {
		return 'err ${err_code_of(r)} ${err_value_summary(r)}'
	}
	if cb_is_response(r) {
		return 'response ${http_response_status(r)} body ${http_body_octets(r.element()).len} bytes'
	}
	return 'other node'
}

// cb_err_ok — the row's node is an [err] (with this code, when code != '') and
// not a response.
fn cb_err_ok(row string, r cx.Node, want_code string) bool {
	ok := is_err_value(r) && (want_code == '' || err_code_of(r).ends_with(want_code)) && !cb_is_response(r)
	want := if want_code == '' { 'err (any code)' } else { 'err ${want_code}' }
	eprintln('CB ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want ${want}, got ${cb_desc(r)}')
	return ok
}

// cb_resp_ok — the row's node is a response with this status and exactly these
// body bytes.
fn cb_resp_ok(row string, r cx.Node, status int, body string) bool {
	mut ok := cb_is_response(r) && !is_err_value(r) && http_response_status(r) == status
	if ok {
		ok = http_body_octets(r.element()) == body.bytes()
	}
	eprintln('CB ROW ${row} ${if ok { 'GREEN' } else { 'RED' }} want response ${status} body ${body.len} bytes, got ${cb_desc(r)}')
	return ok
}

const cb_sixty = 'x'.repeat(60)
const cb_unframed = 'HTTP/1.1 200 OK\r\n\r\n${cb_sixty}'
const cb_first = 'HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: keep-alive\r\n\r\nhello'

// cb_pooled_cut — exchange 1 complete and parked; response 2 on the same
// connection is unframed, 60 bytes, then the connection is ended by `end`.
fn cb_pooled_cut(row string, tls bool, end string) bool {
	caps_set_all()
	mut s := cb_srv_start(tls, [cb_first, cb_unframed], end)
	r1 := cb_get(s)
	first := cb_resp_ok('${row}-first', r1, 200, 'hello')
	r2 := cb_get(s)
	// let a replayed request (if any) reach the server before counting
	time.sleep(200 * time.millisecond)
	accepts := stdatomic.load_u64(&s.accepts)
	requests := stdatomic.load_u64(&s.requests)
	cb_stop(mut s)
	second := cb_err_ok(row, r2, 'CXER4508')
	wire := accepts == 1 && requests == 2
	eprintln('CB ROW ${row}-wire ${if wire { 'GREEN' } else { 'RED' }} accepts ${accepts} requests ${requests} (want 1 and 2)')
	return first && second && wire
}

// ── a: plain, cut by a reset ──────────────────────────────────────────

fn test_cb_a1_plain_unframed_reset() {
	assert cb_err_ok('a1', cb_one(false, cb_unframed, 'reset'), 'CXER4508')
}

fn test_cb_a2_plain_content_length_short_reset() {
	assert cb_err_ok('a2', cb_one(false, 'HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\n${cb_sixty}',
		'reset'), '')
}

// ── b: https, cut ─────────────────────────────────────────────────────

fn test_cb_b1_tls_unframed_no_close_notify() {
	assert cb_err_ok('b1', cb_one(true, cb_unframed, 'fin'), 'CXER4508')
}

fn test_cb_b2_tls_unframed_reset() {
	assert cb_err_ok('b2', cb_one(true, cb_unframed, 'reset'), 'CXER4508')
}

// ── c: clean ends (controls) ──────────────────────────────────────────

fn test_cb_c1_plain_unframed_fin() {
	assert cb_resp_ok('c1', cb_one(false, cb_unframed, 'fin'), 200, cb_sixty)
}

fn test_cb_c2_tls_unframed_close_notify() {
	assert cb_resp_ok('c2', cb_one(true, cb_unframed, 'notify'), 200, cb_sixty)
}

fn test_cb_c3_tls_content_length_complete_no_close_notify() {
	assert cb_resp_ok('c3', cb_one(true, 'HTTP/1.1 200 OK\r\nContent-Length: 60\r\n\r\n${cb_sixty}',
		'fin'), 200, cb_sixty)
}

fn test_cb_c4_pooled_stale_redials() {
	caps_set_all()
	// exchange 1 complete and parked; the server closes the idle connection
	// 50 ms later; request 2 at 100 ms finds it dead and dials a second one
	mut s := cb_srv_start(false, [cb_first], 'fin')
	r1 := cb_get(s)
	first := cb_resp_ok('c4-first', r1, 200, 'hello')
	time.sleep(100 * time.millisecond)
	r2 := cb_get(s)
	second := cb_resp_ok('c4', r2, 200, 'hello')
	accepts := stdatomic.load_u64(&s.accepts)
	cb_stop(mut s)
	wire := accepts == 2
	eprintln('CB ROW c4-wire ${if wire { 'GREEN' } else { 'RED' }} accepts ${accepts} (want 2)')
	assert first && second && wire
}

fn test_cb_c5_tls_net_close_id() {
	assert cb_resp_ok('c5', cb_one(true, cb_unframed, 'netclose'), 200, cb_sixty)
}

// c6 — a cx TLS handle writes a 4 MB unframed body and closes through
// net_close_id at once (no wait): the close_notify must reach the wire behind
// the body, so the fixed client reads all 4 MB as a response.
fn test_cb_c6_tls_net_close_id_4mb_at_once() {
	mut big := []u8{len: 4 * 1024 * 1024}
	for i in 0 .. big.len {
		big[i] = u8(32 + (i * 7 + i / 4093) % 95)
	}
	body := big.bytestr()
	caps_set_all()
	mut s := cb_srv_start(true, ['HTTP/1.1 200 OK\r\n\r\n${body}'], 'netclose')
	s.wait_ms = 0
	r := cb_get(s)
	cb_stop(mut s)
	assert cb_resp_ok('c6', r, 200, body)
}

// c7 (S4, design-core332b 11:06) — a TLS peer sends a request and resets;
// the cx TLS handle reads the request, then reads the reset, then is closed
// through net_close_id. The close_notify of design point 4 must not be written
// to the reset socket in a way that kills the process (SIGPIPE): the test
// process must be alive at its assert.
fn cb_c7_server(mut l mbedtls.SSLListener, done chan string) {
	mut c := l.accept() or {
		done <- 'accept: ${err.msg()}'
		return
	}
	id := net_register(&NetHandle{
		kind:      'socket'
		transport: 'tls'
		state:     'open'
		is_open:   true
		secure:    true
		ssl:       c
	})
	mut h := net_lookup(id) or {
		done <- 'no handle'
		return
	}
	mut buf := []u8{len: 4096}
	n1 := net_h_read(mut h, mut buf) or { -1 }
	mut why := ''
	n2 := net_h_read(mut h, mut buf) or {
		why = err.msg()
		-1
	}
	net_close_id(id)
	done <- 'read ${n1} then ${n2} (${why}); closed'
}

fn test_cb_c7_tls_handle_reads_reset_then_net_close_id() {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   cb_cert
		cert_key:               cb_key
		in_memory_verification: true
	}) or { panic('listen tls: ${err}') }
	port := int((l.addr() or { panic(err) }).port() or { panic('port') })
	done := chan string{cap: 1}
	spawn cb_c7_server(mut l, done)
	mut c := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{}) or { panic(err) }
	c.dial('127.0.0.1', port) or { panic('dial: ${err}') }
	c.write_string('GET /x HTTP/1.1\r\nHost: localhost\r\n\r\n') or {}
	time.sleep(50 * time.millisecond)
	cb_reset(c.handle)
	mut got := ''
	select {
		g := <-done {
			got = g
		}
		5 * time.second {
			got = 'no answer in 5 s'
		}
	}
	l.shutdown() or {}
	ok := got.ends_with('closed')
	eprintln('CB ROW c7 ${if ok { 'GREEN' } else { 'RED' }} want the process alive after net_close_id of a reset TLS handle, got ${got}')
	assert ok
}

// c8 (S4, design-core331d 12:0x, DESIGN-332 amendments 2 + 3) — the same
// close as c7, but in a CHILD process that opens no TLS listener.
// mbedtls_net_bind (SSLListener.init) sets SIGPIPE to SIG_IGN for the whole
// process, so c7's process cannot die of SIGPIPE whatever the close does; a cx
// program that is only a TLS client never takes SIGPIPE off its default. The
// child is this test binary run again with CB_C8_CHILD=<port>: testsuite_begin
// sets SIGPIPE back to its default (inherited as ignored from this process
// otherwise: an ignored disposition survives exec) and hands it to
// cb_c8_child before any row runs. It dials the parent's TLS stub the way cx
// does (net.dial_tcp + SSLConn.connect; SSLConn.dial would run mbedtls
// net_prepare() = SIG_IGN, amendment 3), writes a request through a cx net
// handle, reads until the read fails (the stub resets after the request),
// reads SIGPIPE's disposition (/proc/self/status SigIgn on linux), closes
// through net_close_id, prints one line and exits 0. The row asserts the
// child's exit code 0 and its line, and fails BLIND when SIGPIPE was ignored
// at the close; a child ended by SIGPIPE exits 141 with no line. The verdict
// is the Linux read (macOS sets SO_NOSIGPIPE on a dialled socket).
fn testsuite_begin() {
	port := os.getenv('CB_C8_CHILD')
	if port != '' {
		// the parent holds TLS listeners, so its SIGPIPE is SIG_IGN, and an
		// ignored disposition is inherited across exec: give the child the
		// default a cx program starts with (SIG_DFL is 0 on linux and darwin)
		unsafe { C.signal(13, nil) }
		line := cb_c8_child(port.int())
		println(line)
		flush_stdout()
		exit(0)
	}
	port9 := os.getenv('CB_C9_CHILD')
	if port9 != '' {
		// as c8: SIGPIPE back to the default a cx program starts with
		unsafe { C.signal(13, nil) }
		line := cb_c9_child(port9.int())
		println(line)
		flush_stdout()
		exit(0)
	}
}

// cb_c8_sigign — SIGPIPE's ignore bit (0x1000) in this process's SigIgn mask
// (linux /proc/self/status), read just before the close; 'n/a' elsewhere.
fn cb_c8_sigign() string {
	$if linux {
		for ln in os.read_lines('/proc/self/status') or { []string{} } {
			if ln.starts_with('SigIgn:') {
				mask := ln.all_after(':').trim_space().parse_uint(16, 64) or { return 'unread' }
				return if mask & 0x1000 != 0 { 'ignored' } else { 'default' }
			}
		}
		return 'unread'
	} $else {
		return 'n/a'
	}
}

// cb_c8_child dials the way cx does (net_dial_tls_real_any: net.dial_tcp, then
// new_ssl_conn + connect over that socket) — NOT SSLConn.dial, whose
// mbedtls_net_connect runs net_prepare() and so sets SIGPIPE to SIG_IGN for the
// process (the blindness of c7, amendment 3).
fn cb_c8_child(port int) string {
	mut tcp := net.dial_tcp('127.0.0.1:${port}') or { return 'C8 CHILD dial: ${err.msg()}' }
	mut c := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{}) or {
		tcp.close() or {}
		return 'C8 CHILD new: ${err.msg()}'
	}
	c.connect(mut tcp, 'localhost') or { return 'C8 CHILD connect: ${err.msg()}' }
	id := net_register(&NetHandle{
		kind:      'socket'
		transport: 'tls'
		state:     'open'
		is_open:   true
		secure:    true
		ssl:       c
	})
	mut h := net_lookup(id) or { return 'C8 CHILD no handle' }
	net_h_write(mut h, 'GET /x HTTP/1.1\r\nHost: localhost\r\n\r\n'.bytes()) or {
		return 'C8 CHILD write: ${err.msg()}'
	}
	mut buf := []u8{len: 4096}
	mut reads := 0
	mut why := ''
	for reads < 16 {
		n := net_h_read(mut h, mut buf) or {
			why = err.msg()
			break
		}
		reads++
		if n <= 0 {
			why = 'read ${n}'
			break
		}
	}
	sigpipe := cb_c8_sigign()
	println('C8 CHILD sigpipe ${sigpipe} before net_close_id')
	flush_stdout()
	net_close_id(id)
	return 'C8 CHILD closed after ${reads} reads (${why}) sigpipe ${sigpipe}'
}

fn cb_c8_server(mut l mbedtls.SSLListener, done chan string) {
	mut c := l.accept() or {
		done <- 'accept: ${err.msg()}'
		return
	}
	mut buf := []u8{len: 4096}
	n := c.read(mut buf) or { -1 }
	time.sleep(50 * time.millisecond)
	cb_reset(c.handle)
	done <- 'stub read ${n} then reset'
}

fn test_cb_c8_tls_client_only_child_reads_reset_then_net_close_id() {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   cb_cert
		cert_key:               cb_key
		in_memory_verification: true
	}) or { panic('listen tls: ${err}') }
	port := int((l.addr() or { panic(err) }).port() or { panic('port') })
	done := chan string{cap: 1}
	spawn cb_c8_server(mut l, done)
	exe := os.executable()
	r := os.execute('CB_C8_CHILD=${port} "${exe}" 2>&1; echo "C8 RC=$?"')
	mut srv := ''
	select {
		g := <-done {
			srv = g
		}
		5 * time.second {
			srv = 'stub: no answer in 5 s'
		}
	}
	l.shutdown() or {}
	out := r.output.trim_space()
	blind := out.contains('sigpipe ignored')
	ok := out.contains('C8 CHILD closed after') && out.ends_with('C8 RC=0') && !blind
	got := out.replace('\n', ' | ')
	verdict := if ok {
		'GREEN'
	} else if blind {
		'RED BLIND (SIGPIPE ignored in the child: the row cannot see the death)'
	} else {
		'RED'
	}
	eprintln('CB ROW c8 ${verdict} want a TLS-client-only process alive (exit 0, its line) after net_close_id of a reset TLS handle, got [${got}] (${srv})')
	assert ok
}

// c9 (https://github.com/cx-home/cx-core-code/issues/335, DESIGN-335 S1) — c8's
// child with one difference: it reads with h.ssl.read DIRECTLY, not through
// net_h_read. The failed read consumes the stub's reset (SO_ERROR reads 0 after
// it) and tls_io_failed stays false, so net_close_id reaches
// net_tls_close_notify and its alert write goes to a reset peer: with SIGPIPE
// at its default and no MSG_NOSIGNAL / handler swap that write kills the
// process (exit 141, no line). This is the case the #332 S4 handler swap
// guarded and V 38eb1f71fa's MSG_NOSIGNAL (cx-home/v#110) guards now; c8 cannot
// reach it, since its failed read sets tls_io_failed. The child prints
// 'C9 CHILD flag <tls_io_failed> soerr <SO_ERROR> sigpipe <disposition>'
// before the close, then its closed line, and exits 0. The row asserts the
// child's line, flag false, soerr 0 and exit 0, and fails BLIND when SIGPIPE
// was ignored at the close. The verdict is the Linux read (macOS sets
// SO_NOSIGPIPE on the socket in net_tls_close_notify).
fn cb_c9_child(port int) string {
	mut tcp := net.dial_tcp('127.0.0.1:${port}') or { return 'C9 CHILD dial: ${err.msg()}' }
	mut c := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{}) or {
		tcp.close() or {}
		return 'C9 CHILD new: ${err.msg()}'
	}
	c.connect(mut tcp, 'localhost') or { return 'C9 CHILD connect: ${err.msg()}' }
	id := net_register(&NetHandle{
		kind:      'socket'
		transport: 'tls'
		state:     'open'
		is_open:   true
		secure:    true
		ssl:       c
	})
	mut h := net_lookup(id) or { return 'C9 CHILD no handle' }
	net_h_write(mut h, 'GET /x HTTP/1.1\r\nHost: localhost\r\n\r\n'.bytes()) or {
		return 'C9 CHILD write: ${err.msg()}'
	}
	mut buf := []u8{len: 4096}
	mut reads := 0
	mut why := ''
	for reads < 16 {
		// h.ssl.read, not net_h_read: the failure does not set tls_io_failed
		n := h.ssl.read(mut buf) or {
			why = err.msg()
			break
		}
		reads++
		if n <= 0 {
			why = 'read ${n}'
			break
		}
	}
	mut soerr := 0
	mut sl := u32(sizeof(int))
	C.getsockopt(i32(h.ssl.handle), i32(C.SOL_SOCKET), i32(C.SO_ERROR), voidptr(&soerr),
		&sl)
	sigpipe := cb_c8_sigign()
	println('C9 CHILD flag ${h.tls_io_failed} soerr ${soerr} sigpipe ${sigpipe} after ${reads} reads (${why}), before net_close_id')
	flush_stdout()
	net_close_id(id)
	return 'C9 CHILD closed after ${reads} reads (${why}) sigpipe ${sigpipe}'
}

fn test_cb_c9_tls_client_only_child_direct_read_reset_then_net_close_id() {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   cb_cert
		cert_key:               cb_key
		in_memory_verification: true
	}) or { panic('listen tls: ${err}') }
	port := int((l.addr() or { panic(err) }).port() or { panic('port') })
	done := chan string{cap: 1}
	spawn cb_c8_server(mut l, done)
	exe := os.executable()
	r := os.execute('CB_C9_CHILD=${port} "${exe}" 2>&1; echo "C9 RC=$?"')
	mut srv := ''
	select {
		g := <-done {
			srv = g
		}
		5 * time.second {
			srv = 'stub: no answer in 5 s'
		}
	}
	l.shutdown() or {}
	out := r.output.trim_space()
	blind := out.contains('sigpipe ignored')
	state := out.contains('C9 CHILD flag false soerr 0 ')
	ok := state && out.contains('C9 CHILD closed after') && out.ends_with('C9 RC=0') && !blind
	got := out.replace('\n', ' | ')
	verdict := if ok {
		'GREEN'
	} else if blind {
		'RED BLIND (SIGPIPE ignored in the child: the row cannot see the death)'
	} else if !state && out.contains('C9 CHILD flag ') {
		'RED NOT-REACHED (the close write is not reached: flag set or a pending socket error)'
	} else {
		'RED'
	}
	eprintln('CB ROW c9 ${verdict} want a TLS-client-only process alive (exit 0, its line) after net_close_id of a TLS handle whose reset a direct ssl read consumed (flag false, soerr 0), got [${got}] (${srv})')
	assert ok
}

// ── d: pooled, the second response cut — no replay ────────────────────

fn test_cb_d1_pooled_plain_second_cut_reset() {
	assert cb_pooled_cut('d1', false, 'reset')
}

fn test_cb_d2_pooled_tls_second_cut_no_close_notify() {
	assert cb_pooled_cut('d2', true, 'fin')
}

// ── e: sse-connect's non-2xx drain (S3) ───────────────────────────────

fn cb_sse_one(resp string) cx.Node {
	caps_set_all()
	mut s := cb_srv_start(false, [resp], 'fin')
	r := http_sse_open_source('http://127.0.0.1:${s.port}/x', http_null(), '')
	cb_stop(mut s)
	return r
}

fn test_cb_e1_sse_non2xx_content_length_short() {
	assert cb_err_ok('e1', cb_sse_one('HTTP/1.1 500 Internal Server Error\r\nContent-Length: 100\r\n\r\n${cb_sixty}'),
		'CXER4536')
}

fn test_cb_e2_sse_non2xx_chunked() {
	body := 'first chunk;second'
	assert cb_resp_ok('e2', cb_sse_one('HTTP/1.1 500 Internal Server Error\r\nTransfer-Encoding: chunked\r\n\r\nc\r\nfirst chunk;\r\n6\r\nsecond\r\n0\r\n\r\n'),
		500, body)
}
