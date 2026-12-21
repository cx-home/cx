// http_h2_conformance_test.v — cx-platform-xap#20 "an h2spec-class conformance
// pass" for the HTTP/2 serve path (spec/03-approved/platform/http.md §13).
//
// The server is a cx program: one [?http-service] with `[tls cert= key=]`, so
// ALPN selects h2 and every case below talks to the platform's own h2 serve
// loop. The V side is the client and builds every frame BY HAND (the
// 9-octet header, payloads, HPACK octets), malformed ones included — the
// h2spec 2.x approach: its http2/ sections (RFC 9113, ex-7540) and hpack/
// sections (RFC 7541), case by case, with h2spec's ids.
//
// One fresh TLS connection per case. The answers the RFC requires:
//   - a CONNECTION error is a GOAWAY carrying the named code (stricter than
//     h2spec, which also accepts a bare close: this server always says why);
//   - a STREAM error is RST_STREAM on that stream with the code, or a GOAWAY
//     with it (an endpoint may widen a stream error, RFC 9113 §5.4);
//   - "ignore" is proven by a PING sent AFTER the frame under test coming back
//     ACKed with its payload: the connection is alive and processed in order;
//   - a response case reads the :status (and the DATA) back.
//
// Each case prints `h2conf <id> PASS|FAIL <detail>`; the test fails naming
// every failed case, and the last line is the pass count.
module main

import net
import net.mbedtls
import os
import time
import cxnet
import testenv

const hc_cert = '-----BEGIN CERTIFICATE-----
MIIEOTCCAyECFG64Q2g46jZb3kRbDOJWX/BwjSp6MA0GCSqGSIb3DQEBCwUAMEUx
CzAJBgNVBAYTAkFVMRMwEQYDVQQIDApTb21lLVN0YXRlMSEwHwYDVQQKDBhJbnRl
cm5ldCBXaWRnaXRzIFB0eSBMdGQwIBcNMjMwODAyMTcyOTQyWhgPMjA1MDEyMTcx
NzI5NDJaMGsxCzAJBgNVBAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMRQwEgYD
VQQHDAtMb3MgQW5nZWxlczEdMBsGA1UECgwUQ2F0YWx5c3QgRGV2ZWxvcG1lbnQx
EjAQBgNVBAMMCWxvY2FsaG9zdDCCAiIwDQYJKoZIhvcNAQEBBQADggIPADCCAgoC
ggIBALqAI4fqUi+QBVWcsXglouLdOML5+w0+1hSR1KdO0Q5XPdQAs/yYWJ+KUkDw
G++rfy9DUPq7FNRBVurXQkcAtn6gXdllGUSjwUiDo/N4mMOyS/2sufBuaeww7jVi
rppH+zwP1tUnjRd6khl6bi1Ian9VSzr3Iy9CkXIg1GU4CPXkOydLeoQfepXxWoK1
OUNwT3VKC/stAfY3j/NIIeiJYkyuRGFCkxn/BUjN+AsXiTugRcYKEFHdIPkOuCXp
Ybhf+lLsczpxCs3rdZG9b/N6mEDCzXTmeHkmsjdPTf+1k5DZZvKzVBBrgdxCgBb7
5RwjF5v9WmnIc33wWgfJC6FaUzj9NYxYUbPHD+jTz0rJB/jj4u/xJlM/e5NRmXdW
70pOMKXtWjRSolLOFIPKLY1qs3KMTAZxKKWPDDF7WlMJxMRt7nnnks5yw43Nog4C
jDLk1ZgETnPpLgo3jbmJdIv+OHKTJrBlVvDq7VTyixCoS5G8KoOmyQJhaXG6NwE2
iVhH5JIKgzgCfetfDsnjxqJ/qtrFXPa8FF2TsomD0NK/GZmIcs+9OeVB75Jn5uhF
fLHScpiTbuu5w3P/LI/MqihLRB6RRNnRzPH8fIg5bYC9b770ta/8GcFRuYE8t+UR
GtqXJoIKixbDlqV54kal8FQzYzhETf9+NM6Kb/lKEfG/pslvAgMBAAEwDQYJKoZI
hvcNAQELBQADggEBALI3uNiNO0QE1brA3QYFK+d9ZroB72NrJ0UNkzYHDg2Fc6xg
4aVVfaxY08+TmKc0JlMOW+pUxeCW/+UBSngdQiR9EE9xm0k0XIrAsy9RXxRvEtPu
M1VI2h7ayp1Y2BrnQinevTSgtqLRyS1VbOFRl1FiyVvinw2I0KsDdAMNevAPXcOa
Q8pUgUq6f56DkhocQaj+hxD/uV8HryNxuoSXnPhvfTN3z4YRGzsaWevJ9EYJliOM
+XugcqfFJ+W7/QCEcAHCL+Bw6OydG5NFORr3p57PXjjcL/uKmxPBrWg2Bz6uT4uR
Mhj0zttiFHLAt9jGfyk6W57UNUja1e1ggftJJhs=
-----END CERTIFICATE-----
'

const hc_key = '-----BEGIN RSA PRIVATE KEY-----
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
-----END RSA PRIVATE KEY-----
'

// the GET / body: longer than the 1-, 2- and 3-octet windows the flow-control
// cases open, so each of them sees a partial DATA frame first
const hc_body = 'hello-h2-conformance'

// frame types the platform codec does not name
const hc_priority = u8(0x2)
const hc_push_promise = u8(0x5)

// error codes (RFC 9113 §7)
const e_no = u32(0x0)
const e_protocol = u32(0x1)
const e_flow = u32(0x3)
const e_closed = u32(0x5)
const e_frame_size = u32(0x6)
const e_refused = u32(0x7)
const e_compression = u32(0x9)

const hc_wait = 5 * time.second

fn hc_write_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

fn hc_server_prog(port int, cert string, key string) string {
	return '[?lib \'cx-platform/http\' as=http]\n' + '[?http-service\n' +
		'   [name "h2conf"]\n' + '   [on http]\n' + '   [port ${port}]\n' +
		'   [bind-host "127.0.0.1"]\n' + '   [block true]\n' +
		'   [tls cert="${cert}" key="${key}"]\n' + '   [resource [GET "/"]\n' +
		'     [response status=200 [body "${hc_body}"]]]\n' + '   [resource [POST "/"]\n' +
		'     [response status=200 [body "posted"]]]]\n'
}

fn hc_pid_alive(pid string) bool {
	return pid != '' && os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

fn hc_wait_listener(pid string, port int) bool {
	deadline := time.now().add(20 * time.second)
	for time.now() < deadline {
		if !hc_pid_alive(pid) {
			return false
		}
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		c.close() or {}
		if !hc_listener_is(pid, port) {
			// a neighbour answers on this port: ours is still starting, or
			// lost the bind and exits (the pid check above ends the wait)
			time.sleep(50 * time.millisecond)
			continue
		}
		return true
	}
	return false
}

// hc_listener_is: the listener on `port` is `pid`'s, read back from the OS
// (lsof, else ss — the shape test_real_socket_omitted_host_binds_loopback in
// cx-platform-net reads it with). Concurrent suites salt ports into bands that
// overlap, and the loop runs the socket suites side by side: a readiness probe
// that any listener answered adopted a neighbour's server while ours had lost
// the bind (cx-platform-net#18, cx-platform-xap#24). With neither tool on the
// box the dial alone decides, as before.
fn hc_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

// hc_start_server: a port outside the ephemeral range (41000-41899), salted
// by pid and clock; a bind collision retries on another (the pid must be OURS
// and alive while its port answers — the http_h2_serve_test discipline).
fn hc_start_server() (int, string) {
	return hc_start_server_env('')
}

// hc_start_server_env — hc_start_server with `env` (e.g. `CX_TLS_REACTOR=1`)
// in the server's environment.
fn hc_start_server_env(env string) (int, string) {
	cert := hc_write_tmp('h2conf_cert_${os.getpid()}.pem', hc_cert)
	key := hc_write_tmp('h2conf_key_${os.getpid()}.pem', hc_key)
	out_file := os.join_path(os.temp_dir(), 'h2conf_srv_${os.getpid()}.log')
	for _ in 0 .. 8 {
		salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 900
		port := 41000 + int(salt)
		prog := hc_write_tmp('h2conf_srv_${os.getpid()}.cx', hc_server_prog(port, cert,
			key))
		pid := os.execute('${env} ${testenv.cx_bin()} --allow-net ${prog} >${out_file} 2>&1 & echo \$!').output.trim_space()
		if hc_wait_listener(pid, port) {
			testenv.reap_with_parent(pid)
			return port, pid
		}
		if pid != '' {
			os.execute('kill ${pid} 2>/dev/null')
		}
		log := os.read_file(out_file) or { '' }
		if !log.contains('socket error: 48') {
			assert false, 'h2conf server failed to start (log ${out_file}):\n${log}'
			return 0, ''
		}
		time.sleep(100 * time.millisecond)
	}
	assert false, 'h2conf server could not bind a port after 8 attempts'
	return 0, ''
}

fn hc_stop_server(pid string) {
	if pid == '' {
		return
	}
	os.execute('kill ${pid} 2>/dev/null')
	for _ in 0 .. 40 {
		if !hc_pid_alive(pid) {
			return
		}
		time.sleep(50 * time.millisecond)
	}
	os.execute('kill -9 ${pid} 2>/dev/null')
}

// ── raw frames ──────────────────────────────────────────────────────────────

fn fr(typ u8, flags u8, sid u32, payload []u8) []u8 {
	n := payload.len
	mut b := [u8(n >> 16), u8(n >> 8), u8(n), typ, flags, u8(sid >> 24), u8(sid >> 16),
		u8(sid >> 8), u8(sid)]
	b << payload
	return b
}

fn u32be(v u32) []u8 {
	return [u8(v >> 24), u8(v >> 16), u8(v >> 8), u8(v)]
}

fn setting(id u16, v u32) []u8 {
	mut b := [u8(id >> 8), u8(id)]
	b << u32be(v)
	return b
}

// lit: a literal header field without indexing, new name, no Huffman
// (RFC 7541 §6.2.2) — the encoding every case uses unless it is testing HPACK.
fn lit(name string, value string) []u8 {
	mut b := [u8(0x00)]
	b << hc_str(name)
	b << hc_str(value)
	return b
}

fn hc_str(s string) []u8 {
	mut b := []u8{}
	hc_int(mut b, s.len, 7, 0)
	b << s.bytes()
	return b
}

fn hc_int(mut out []u8, value int, prefix int, high u8) {
	max := (1 << prefix) - 1
	if value < max {
		out << high | u8(value)
		return
	}
	out << high | u8(max)
	mut v := value - max
	for v >= 0x80 {
		out << u8((v & 0x7f) | 0x80)
		v >>= 7
	}
	out << u8(v)
}

fn (c &HC) req(method string, path string) []u8 {
	mut b := []u8{}
	b << lit(':method', method)
	b << lit(':scheme', 'https')
	b << lit(':path', path)
	b << lit(':authority', '127.0.0.1:${c.port}')
	return b
}

fn (c &HC) get() []u8 {
	return c.req('GET', '/')
}

fn cat(parts ...[]u8) []u8 {
	mut b := []u8{}
	for p in parts {
		b << p
	}
	return b
}

// ── the client connection ───────────────────────────────────────────────────

@[heap]
struct HC {
mut:
	conn   &mbedtls.SSLConn = unsafe { nil }
	port   int
	reader cxnet.H2FrameReader
	frames []cxnet.H2Frame // every frame received, in order
	seen   int             // frames[..seen] already consumed by an expectation
	eof    bool
	dec    cxnet.HpackDecoder
	srv    []cxnet.H2Setting
}

fn hc_tls_timeout(e IError) bool {
	if e.code() == net.err_timed_out_code || e.code() == -26624 {
		return true
	}
	m := e.msg()
	return m.contains('timed out') || m.contains('did not receive any data')
}

// hc_dial opens TLS+ALPN h2 with the handshake on its OWN budget, then sets
// the 50 ms frame-read tick the cases poll with (cx-platform-net#18): mbedtls
// applies the conf read timeout to every handshake read, so dialling with the
// tick made one slow round trip on a loaded box (the loop's ticks run at load
// 100+) fail the case with MBEDTLS_ERR_SSL_TIMEOUT before any h2 byte moved.
const hc_handshake_budget = 10 * time.second
const hc_tick = 50 * time.millisecond

fn hc_dial(port int) !&mbedtls.SSLConn {
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		alpn_protocols: ['h2']
		read_timeout:   hc_handshake_budget
	})!
	conn.dial('127.0.0.1', port)!
	conn.set_read_timeout(hc_tick)
	return conn
}

// hc_open dials TLS+ALPN h2 and runs the handshake h2spec runs before every
// case: preface + the client SETTINGS, the server's SETTINGS read and ACKed,
// the ACK of ours read.
fn hc_open(port int, settings []u8) !&HC {
	mut conn := hc_dial(port)!
	if conn.negotiated_alpn() != 'h2' {
		return error('ALPN chose `${conn.negotiated_alpn()}`, not h2')
	}
	mut c := &HC{
		conn: conn
		port: port
		dec:  cxnet.new_hpack_decoder(4096)
	}
	c.send(cat(cxnet.h2_preface.bytes(), fr(cxnet.h2_settings, 0, 0, settings)))!
	mut got_srv := false
	mut got_ack := false
	deadline := time.now().add(hc_wait)
	for !(got_srv && got_ack) && time.now() < deadline {
		f := c.next(deadline) or { break }
		if f.typ == cxnet.h2_settings {
			if f.has_flag(cxnet.h2_flag_ack) {
				got_ack = true
			} else {
				got_srv = true
				c.srv = cxnet.h2_parse_settings(f.payload) or { []cxnet.H2Setting{} }
				c.send(fr(cxnet.h2_settings, cxnet.h2_flag_ack, 0, []u8{}))!
			}
		}
	}
	if !got_srv {
		return error('no server SETTINGS')
	}
	if !got_ack {
		return error('no SETTINGS ACK for the client SETTINGS')
	}
	c.seen = c.frames.len
	return c
}

fn (mut c HC) send(b []u8) ! {
	c.conn.write(b)!
}

fn (mut c HC) close() {
	c.conn.shutdown() or {}
}

// next returns the next unconsumed frame, reading more until `deadline`.
fn (mut c HC) next(deadline time.Time) ?cxnet.H2Frame {
	mut buf := []u8{len: 65536}
	for {
		if c.seen < c.frames.len {
			f := c.frames[c.seen]
			c.seen++
			return f
		}
		if c.eof || time.now() >= deadline {
			return none
		}
		n := c.conn.read(mut buf) or {
			if hc_tls_timeout(err) {
				continue
			}
			c.eof = true
			return none
		}
		if n <= 0 {
			c.eof = true
			return none
		}
		c.reader.feed(buf[..n].clone())
		for {
			f := c.reader.next() or { break }
			c.frames << f
		}
	}
	return none
}

fn code_of(p []u8, at int) u32 {
	if p.len < at + 4 {
		return 0xffffffff
	}
	return u32(p[at]) << 24 | u32(p[at + 1]) << 16 | u32(p[at + 2]) << 8 | u32(p[at + 3])
}

fn codes_str(codes []u32) string {
	return codes.map('0x${it:x}').join('|')
}

// conn_error: a GOAWAY whose code is one of `codes`, then the close.
fn (mut c HC) conn_error(codes []u32) (bool, string) {
	deadline := time.now().add(hc_wait)
	for {
		f := c.next(deadline) or {
			return false, if c.eof {
				'closed without a GOAWAY (want ${codes_str(codes)})'
			} else {
				'no GOAWAY in 5 s (want ${codes_str(codes)})'
			}
		}
		if f.typ == cxnet.h2_goaway {
			code := code_of(f.payload, 4)
			if code in codes {
				return true, 'GOAWAY 0x${code:x}'
			}
			return false, 'GOAWAY 0x${code:x}, want ${codes_str(codes)}'
		}
		if f.typ == cxnet.h2_rst_stream {
			return false, 'RST_STREAM 0x${code_of(f.payload, 0):x} on ${f.stream_id}, want a connection error ${codes_str(codes)}'
		}
	}
	return false, ''
}

// stream_error: RST_STREAM on `sid` with one of `codes`, or a GOAWAY with one.
fn (mut c HC) stream_error(sid u32, codes []u32) (bool, string) {
	return c.stream_error_x(sid, codes, false)
}

// stream_error_x with `after_response`: the request itself was well formed and
// its response may come first (the error is for a frame sent after it).
fn (mut c HC) stream_error_x(sid u32, codes []u32, after_response bool) (bool, string) {
	deadline := time.now().add(hc_wait)
	for {
		f := c.next(deadline) or {
			return false, if c.eof {
				'closed without RST_STREAM/GOAWAY (want ${codes_str(codes)})'
			} else {
				'no RST_STREAM in 5 s (want ${codes_str(codes)})'
			}
		}
		if f.typ == cxnet.h2_goaway {
			code := code_of(f.payload, 4)
			return code in codes, 'GOAWAY 0x${code:x}'
		}
		if f.typ == cxnet.h2_rst_stream && f.stream_id == sid {
			code := code_of(f.payload, 0)
			return code in codes, 'RST_STREAM 0x${code:x}'
		}
		if !after_response && f.typ == cxnet.h2_headers && f.stream_id == sid {
			return false, 'a response on stream ${sid}, want ${codes_str(codes)}'
		}
	}
	return false, ''
}

// alive: a PING written now comes back ACKed with its payload, nothing fatal
// before it.
fn (mut c HC) alive() (bool, string) {
	opaque := [u8(0x68), 0x32, 0x63, 0x6f, 0x6e, 0x66, 0x21, 0x21]
	c.send(fr(cxnet.h2_ping, 0, 0, opaque)) or { return false, 'PING write: ${err}' }
	deadline := time.now().add(hc_wait)
	for {
		f := c.next(deadline) or {
			return false, if c.eof { 'closed' } else { 'no PING ACK' }
		}
		if f.typ == cxnet.h2_goaway {
			return false, 'GOAWAY 0x${code_of(f.payload, 4):x}'
		}
		if f.typ == cxnet.h2_ping && f.has_flag(cxnet.h2_flag_ack) && f.payload == opaque {
			return true, 'PING ACK'
		}
	}
	return false, ''
}

struct HResp {
mut:
	status  string
	data    []u8
	frames  []cxnet.H2Frame // DATA frames, in order
	ended   bool
	problem string
}

// response reads stream `sid`'s response: HEADERS (:status), DATA until
// END_STREAM — or until `max_data` octets when a flow-control case stops the
// server partway, then a quiet `settle` to prove nothing more is sent.
fn (mut c HC) response(sid u32, max_data int, settle time.Duration) HResp {
	mut r := HResp{}
	deadline := time.now().add(hc_wait)
	for !r.ended {
		if max_data >= 0 && r.data.len >= max_data && (max_data > 0 || r.status != '') {
			break
		}
		f := c.next(deadline) or {
			r.problem = if c.eof { 'closed' } else { 'timed out (status `${r.status}`, ${r.data.len} octets)' }
			return r
		}
		if f.typ == cxnet.h2_goaway {
			r.problem = 'GOAWAY 0x${code_of(f.payload, 4):x}'
			return r
		}
		if f.stream_id != sid {
			continue
		}
		match f.typ {
			cxnet.h2_rst_stream {
				r.problem = 'RST_STREAM 0x${code_of(f.payload, 0):x}'
				return r
			}
			cxnet.h2_headers {
				hdrs := c.dec.decode(cxnet.h2_headers_block(f)) or {
					r.problem = 'undecodable response HEADERS'
					return r
				}
				for h in hdrs {
					if h.name == ':status' {
						r.status = h.value
					}
				}
				r.ended = f.has_flag(cxnet.h2_flag_end_stream)
			}
			cxnet.h2_data {
				r.data << f.payload
				r.frames << f
				r.ended = f.has_flag(cxnet.h2_flag_end_stream)
			}
			else {}
		}
	}
	if settle > 0 {
		quiet := time.now().add(settle)
		for {
			f := c.next(quiet) or { break }
			if f.stream_id == sid && f.typ == cxnet.h2_data {
				r.problem = 'a DATA frame of ${f.payload.len} past the window'
				return r
			}
		}
	}
	return r
}

// ── the cases ───────────────────────────────────────────────────────────────

struct Case {
	id   string
	desc string
	run  fn (port int) (bool, string) @[required]
}

// sent_then: open, send `b`, judge with `judge`.
fn sent_conn_error(port int, b []u8, codes []u32) (bool, string) {
	mut c := hc_open(port, []u8{}) or { return false, 'handshake: ${err}' }
	defer {
		c.close()
	}
	c.send(b) or { return false, 'write: ${err}' }
	return c.conn_error(codes)
}

fn sent_stream_error(port int, b []u8, sid u32, codes []u32) (bool, string) {
	mut c := hc_open(port, []u8{}) or { return false, 'handshake: ${err}' }
	defer {
		c.close()
	}
	c.send(b) or { return false, 'write: ${err}' }
	return c.stream_error(sid, codes)
}

fn sent_stream_error_after(port int, b []u8, sid u32, codes []u32) (bool, string) {
	mut c := hc_open(port, []u8{}) or { return false, 'handshake: ${err}' }
	defer {
		c.close()
	}
	c.send(b) or { return false, 'write: ${err}' }
	return c.stream_error_x(sid, codes, true)
}

fn sent_alive(port int, b []u8) (bool, string) {
	mut c := hc_open(port, []u8{}) or { return false, 'handshake: ${err}' }
	defer {
		c.close()
	}
	c.send(b) or { return false, 'write: ${err}' }
	return c.alive()
}

// sent_response: the frames are a request on stream `sid`; want :status `want`.
fn sent_response(port int, settings []u8, b fn (c &HC) []u8, sid u32, want string) (bool, string) {
	mut c := hc_open(port, settings) or { return false, 'handshake: ${err}' }
	defer {
		c.close()
	}
	c.send(b(c)) or { return false, 'write: ${err}' }
	r := c.response(sid, -1, 0)
	if r.problem != '' {
		return false, r.problem
	}
	return r.status == want, ':status ${r.status}'
}

fn hdrs(sid u32, flags u8, block []u8) []u8 {
	return fr(cxnet.h2_headers, flags, sid, block)
}

const eh = cxnet.h2_flag_end_headers
const es = cxnet.h2_flag_end_stream

fn get_on(port int, sid u32) []u8 {
	c := HC{
		port: port
	}
	return hdrs(sid, eh | es, c.get())
}

fn post_open(port int, sid u32) []u8 {
	c := HC{
		port: port
	}
	return hdrs(sid, eh, c.req('POST', '/'))
}

fn h2conf_cases() []Case {
	mut cs := []Case{}
	// ── generic (h2spec generic/) ──
	cs << Case{'generic/1/1', 'connection preface + SETTINGS exchange', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		return c.alive()
	}}
	cs << Case{'generic/3/1', 'GET', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			return hdrs(1, eh | es, c.get())
		}, 1, '200')
	}}
	cs << Case{'generic/3/2', 'HEAD (no DATA)', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(hdrs(1, eh | es, c.req('HEAD', '/'))) or { return false, '${err}' }
		r := c.response(1, -1, 0)
		if r.problem != '' {
			return false, r.problem
		}
		return r.status == '200' && r.data.len == 0, ':status ${r.status}, ${r.data.len} DATA octets'
	}}
	cs << Case{'generic/3/3', 'POST with a body', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			return cat(hdrs(1, eh, c.req('POST', '/')), fr(cxnet.h2_data, es, 1, 'posted-body'.bytes()))
		}, 1, '200')
	}}
	cs << Case{'generic/3/4', 'POST with trailers', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			return cat(hdrs(1, eh, c.req('POST', '/')), fr(cxnet.h2_data, 0, 1, 'body'.bytes()),
				hdrs(1, eh | es, lit('x-trailer', 'end')))
		}, 1, '200')
	}}
	cs << Case{'generic/4/1', 'HPACK indexed :method GET (static 2)', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			mut b := [u8(0x82), 0x87, 0x84] // :method GET, :scheme https, :path /
			b << lit(':authority', '127.0.0.1:${c.port}')
			return hdrs(1, eh | es, b)
		}, 1, '200')
	}}
	cs << Case{'generic/4/2', 'HPACK literal with incremental indexing, then indexed', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		mut b := [u8(0x82), 0x87, 0x84]
		b << u8(0x41) // literal w/ incremental indexing, name :authority (static 1)
		b << hc_str('127.0.0.1:${c.port}')
		c.send(hdrs(1, eh | es, b)) or { return false, '${err}' }
		r := c.response(1, -1, 0)
		if r.problem != '' || r.status != '200' {
			return false, 'first: ${r.problem} ${r.status}'
		}
		// dynamic index 62 is that :authority now
		c.send(hdrs(3, eh | es, [u8(0x82), 0x87, 0x84, 0xbe])) or { return false, '${err}' }
		r2 := c.response(3, -1, 0)
		if r2.problem != '' {
			return false, 'second: ${r2.problem}'
		}
		return r2.status == '200', ':status ${r2.status}'
	}}
	cs << Case{'generic/4/3', 'HPACK never-indexed literal', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			mut b := [u8(0x82), 0x87, 0x84]
			b << u8(0x10) // never indexed, new name
			b << hc_str(':authority')
			b << hc_str('127.0.0.1:${c.port}')
			return hdrs(1, eh | es, b)
		}, 1, '200')
	}}
	cs << Case{'generic/4/4', 'HPACK dynamic table size update to 0 at the block start', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			mut b := [u8(0x20), 0x82, 0x87, 0x84]
			b << lit(':authority', '127.0.0.1:${c.port}')
			return hdrs(1, eh | es, b)
		}, 1, '200')
	}}
	cs << Case{'generic/4/5', 'HPACK Huffman-coded value (RFC 7541 C.4.1 www.example.com)', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			mut b := [u8(0x82), 0x87, 0x84, 0x01, 0x8c, 0xf1, 0xe3, 0xc2, 0xe5, 0xf2, 0x3a,
				0x6b, 0xa0, 0xab, 0x90, 0xf4, 0xff]
			return hdrs(1, eh | es, b)
		}, 1, '200')
	}}
	// ── 3.5 connection preface ──
	cs << Case{'http2/3.5/2', 'invalid connection preface -> GOAWAY PROTOCOL_ERROR', fn (p int) (bool, string) {
		mut conn := hc_dial(p) or { return false, '${err}' }
		mut c := &HC{
			conn: conn
			port: p
			dec:  cxnet.new_hpack_decoder(4096)
		}
		defer {
			c.close()
		}
		c.send('INVALID CONNECTION PREFACE\r\n\r\n'.bytes()) or { return false, '${err}' }
		return c.conn_error([e_protocol])
	}}
	// ── 4.1 frame format ──
	cs << Case{'http2/4.1/1', 'unknown frame type is ignored', fn (p int) (bool, string) {
		return sent_alive(p, fr(0x16, 0, 0, [u8(1), 2, 3, 4]))
	}}
	cs << Case{'http2/4.1/2', 'undefined flags on PING are ignored', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(fr(cxnet.h2_ping, 0x16, 0, [u8(0), 0, 0, 0, 0, 0, 0, 7])) or { return false, '${err}' }
		deadline := time.now().add(hc_wait)
		for {
			f := c.next(deadline) or { return false, 'no PING ACK' }
			if f.typ == cxnet.h2_ping && f.has_flag(cxnet.h2_flag_ack) {
				return f.payload == [u8(0), 0, 0, 0, 0, 0, 0, 7], 'PING ACK flags 0x${f.flags:x}'
			}
		}
		return false, ''
	}}
	cs << Case{'http2/4.1/3', 'reserved bit in the stream id is ignored', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			return hdrs(0x80000001, eh | es, c.get())
		}, 1, '200')
	}}
	// ── 4.2 frame size ──
	cs << Case{'http2/4.2/1', 'DATA of 16384 octets is accepted', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			return cat(hdrs(1, eh, c.req('POST', '/')), fr(cxnet.h2_data, es, 1, []u8{len: 16384, init: `a`}))
		}, 1, '200')
	}}
	cs << Case{'http2/4.2/2', 'DATA over SETTINGS_MAX_FRAME_SIZE -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		mut max := 16384
		for s in c.srv {
			if s.id == cxnet.h2_settings_max_frame_size {
				max = int(s.value)
			}
		}
		// the server may refuse on the frame header and close before the
		// payload is written: the write can fail, the GOAWAY is still read
		c.send(cat(post_open(p, 1), fr(cxnet.h2_data, es, 1, []u8{len: max + 1}))) or {}
		return c.stream_error(1, [e_frame_size])
	}}
	cs << Case{'http2/4.2/3', 'HEADERS over SETTINGS_MAX_FRAME_SIZE -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		mut max := 16384
		for s in c.srv {
			if s.id == cxnet.h2_settings_max_frame_size {
				max = int(s.value)
			}
		}
		mut b := c.get()
		b << lit('x-dummy', 'x'.repeat(max))
		c.send(hdrs(1, eh | es, b)) or {}
		return c.conn_error([e_frame_size])
	}}
	// ── 4.3 header compression and decompression ──
	cs << Case{'http2/4.3/1', 'invalid header block fragment -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		// a literal whose value length runs past the block
		return sent_conn_error(p, hdrs(1, eh | es, [u8(0x82), 0x87, 0x84, 0x41, 0x7f, 0x10]),
			[e_compression])
	}}
	cs << Case{'http2/4.3/2', 'PRIORITY inside a header block -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(hdrs(1, es, c.get()), fr(hc_priority, 0, 1, [u8(0), 0,
			0, 0, 16])), [e_protocol])
	}}
	cs << Case{'http2/4.3/3', 'HEADERS to another stream inside a header block -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(hdrs(1, es, c.get()), hdrs(3, eh | es, c.get())), [
			e_protocol,
		])
	}}
	// ── 5.1 stream states ──
	cs << Case{'http2/5.1/1', 'idle: DATA -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_data, es, 1, 'test'.bytes()), [e_protocol])
	}}
	cs << Case{'http2/5.1/2', 'idle: RST_STREAM -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_rst_stream, 0, 1, u32be(e_closed)), [e_protocol])
	}}
	cs << Case{'http2/5.1/3', 'idle: WINDOW_UPDATE -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_window_update, 0, 1, u32be(100)), [e_protocol])
	}}
	cs << Case{'http2/5.1/4', 'idle: CONTINUATION -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, fr(cxnet.h2_continuation, eh, 1, c.get()), [e_protocol])
	}}
	cs << Case{'http2/5.1/5', 'half closed (remote): DATA -> STREAM_CLOSED', fn (p int) (bool, string) {
		return sent_stream_error_after(p, cat(get_on(p, 1), fr(cxnet.h2_data, es, 1, 'test'.bytes())),
			1, [e_closed])
	}}
	cs << Case{'http2/5.1/6', 'half closed (remote): HEADERS -> STREAM_CLOSED', fn (p int) (bool, string) {
		return sent_stream_error_after(p, cat(get_on(p, 1), get_on(p, 1)), 1, [e_closed])
	}}
	cs << Case{'http2/5.1/7', 'half closed (remote): CONTINUATION -> STREAM_CLOSED|PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error_after(p, cat(get_on(p, 1), fr(cxnet.h2_continuation, eh, 1, c.get())),
			1, [e_closed, e_protocol])
	}}
	cs << Case{'http2/5.1/8', 'closed: DATA after RST_STREAM -> STREAM_CLOSED', fn (p int) (bool, string) {
		return sent_stream_error(p, cat(post_open(p, 1), fr(cxnet.h2_rst_stream, 0, 1, u32be(e_closed)),
			fr(cxnet.h2_data, es, 1, 'test'.bytes())), 1, [e_closed])
	}}
	cs << Case{'http2/5.1/9', 'closed: HEADERS after RST_STREAM -> STREAM_CLOSED', fn (p int) (bool, string) {
		return sent_stream_error(p, cat(post_open(p, 1), fr(cxnet.h2_rst_stream, 0, 1, u32be(e_closed)),
			get_on(p, 1)), 1, [e_closed])
	}}
	cs << Case{'http2/5.1/10', 'closed: CONTINUATION after RST_STREAM -> STREAM_CLOSED|PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, cat(post_open(p, 1), fr(cxnet.h2_rst_stream, 0, 1, u32be(e_closed)),
			fr(cxnet.h2_continuation, eh, 1, c.get())), 1, [e_closed, e_protocol])
	}}
	cs << Case{'http2/5.1/11', 'closed: DATA after the response ended -> STREAM_CLOSED', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r := c.response(1, -1, 0)
		if r.problem != '' {
			return false, r.problem
		}
		c.send(fr(cxnet.h2_data, es, 1, 'test'.bytes())) or { return false, '${err}' }
		return c.stream_error(1, [e_closed])
	}}
	cs << Case{'http2/5.1/12', 'closed: HEADERS after the response ended -> STREAM_CLOSED', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r := c.response(1, -1, 0)
		if r.problem != '' {
			return false, r.problem
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		return c.stream_error(1, [e_closed])
	}}
	cs << Case{'http2/5.1/13', 'closed: CONTINUATION after the response ended -> STREAM_CLOSED|PROTOCOL_ERROR', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r := c.response(1, -1, 0)
		if r.problem != '' {
			return false, r.problem
		}
		c.send(fr(cxnet.h2_continuation, eh, 1, c.get())) or { return false, '${err}' }
		return c.stream_error(1, [e_closed, e_protocol])
	}}
	// ── 5.1.1 stream identifiers ──
	cs << Case{'http2/5.1.1/1', 'even-numbered stream id -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, get_on(p, 2), [e_protocol])
	}}
	cs << Case{'http2/5.1.1/2', 'stream id lower than a previous one -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, cat(get_on(p, 5), get_on(p, 3)), [e_protocol])
	}}
	// ── 5.1.2 stream concurrency ──
	cs << Case{'http2/5.1.2/1', 'more streams than SETTINGS_MAX_CONCURRENT_STREAMS -> REFUSED_STREAM|PROTOCOL_ERROR', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		mut max := -1
		for s in c.srv {
			if s.id == cxnet.h2_settings_max_concurrent_streams {
				max = int(s.value)
			}
		}
		if max < 0 {
			return false, 'the server advertises no SETTINGS_MAX_CONCURRENT_STREAMS'
		}
		if max > 4096 {
			return false, 'SETTINGS_MAX_CONCURRENT_STREAMS ${max} — not a bound'
		}
		mut b := []u8{}
		for i in 0 .. max + 1 {
			b << post_open(p, u32(2 * i + 1)) // held open: no END_STREAM
		}
		c.send(b) or { return false, '${err}' }
		return c.stream_error(u32(2 * max + 1), [e_refused, e_protocol])
	}}
	// ── 5.3.1 stream dependencies ──
	cs << Case{'http2/5.3.1/1', 'HEADERS depending on itself -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		mut b := [u8(0), 0, 0, 1, 16]
		b << c.get()
		return sent_stream_error(p, hdrs(1, eh | es | cxnet.h2_flag_priority, b), 1, [
			e_protocol,
		])
	}}
	cs << Case{'http2/5.3.1/2', 'PRIORITY depending on itself -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_stream_error(p, fr(hc_priority, 0, 1, [u8(0), 0, 0, 1, 16]), 1, [
			e_protocol,
		])
	}}
	// ── 5.4.1 connection error handling ──
	cs << Case{'http2/5.4.1/1', 'an invalid PING ends the connection with a GOAWAY', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_ping, 0, 0, [u8(0), 0, 0, 0, 0, 0]), [
			e_frame_size,
		])
	}}
	cs << Case{'http2/5.4.1/2', 'after the GOAWAY the connection closes', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(fr(cxnet.h2_ping, 0, 0, [u8(0), 0, 0, 0, 0, 0])) or { return false, '${err}' }
		ok, d := c.conn_error([e_frame_size])
		if !ok {
			return false, d
		}
		deadline := time.now().add(hc_wait)
		for {
			c.next(deadline) or { break }
		}
		return c.eof, if c.eof { 'closed' } else { 'still open 5 s after the GOAWAY' }
	}}
	// ── 5.5 extending HTTP/2 ──
	cs << Case{'http2/5.5/1', 'unknown extension frame is ignored', fn (p int) (bool, string) {
		return sent_alive(p, fr(0xff, 0, 0, [u8(0), 0, 0, 0, 0, 0, 0, 0]))
	}}
	cs << Case{'http2/5.5/2', 'unknown extension frame inside a header block -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(hdrs(1, es, c.get()), fr(0xff, 0, 1, [u8(0), 0, 0, 0])),
			[e_protocol])
	}}
	// ── 6.1 DATA ──
	cs << Case{'http2/6.1/1', 'DATA on stream 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, cat(post_open(p, 1), fr(cxnet.h2_data, es, 0, 'test'.bytes())),
			[e_protocol])
	}}
	cs << Case{'http2/6.1/2', 'DATA on a half-closed (remote) stream -> STREAM_CLOSED', fn (p int) (bool, string) {
		return sent_stream_error_after(p, cat(get_on(p, 1), fr(cxnet.h2_data, es, 1, 'test'.bytes())),
			1, [e_closed])
	}}
	cs << Case{'http2/6.1/3', 'DATA with an invalid pad length -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		// pad length 6 in a 5-octet payload
		return sent_conn_error(p, cat(post_open(p, 1), fr(cxnet.h2_data, es | cxnet.h2_flag_padded,
			1, [u8(6), 0x74, 0x65, 0x73, 0x74])), [e_protocol])
	}}
	// ── 6.2 HEADERS ──
	cs << Case{'http2/6.2/1', 'HEADERS without END_HEADERS then PRIORITY -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(hdrs(1, es, c.get()), fr(hc_priority, 0, 3, [u8(0), 0,
			0, 1, 16])), [e_protocol])
	}}
	cs << Case{'http2/6.2/2', 'HEADERS to another stream while a block is open -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(hdrs(1, es, c.get()), hdrs(3, eh | es, c.get())), [
			e_protocol,
		])
	}}
	cs << Case{'http2/6.2/3', 'HEADERS on stream 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, get_on(p, 0), [e_protocol])
	}}
	cs << Case{'http2/6.2/4', 'HEADERS with an invalid pad length -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		mut b := [u8(255)]
		b << c.get()
		return sent_conn_error(p, hdrs(1, eh | es | cxnet.h2_flag_padded, b), [e_protocol])
	}}
	// ── 6.3 PRIORITY ──
	cs << Case{'http2/6.3/1', 'PRIORITY on stream 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(hc_priority, 0, 0, [u8(0), 0, 0, 1, 16]), [e_protocol])
	}}
	cs << Case{'http2/6.3/2', 'PRIORITY of length 4 -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		return sent_stream_error(p, fr(hc_priority, 0, 1, [u8(0), 0, 0, 3]), 1, [e_frame_size])
	}}
	// ── 6.4 RST_STREAM ──
	cs << Case{'http2/6.4/1', 'RST_STREAM on stream 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_rst_stream, 0, 0, u32be(e_closed)), [e_protocol])
	}}
	cs << Case{'http2/6.4/2', 'RST_STREAM on an idle stream -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_rst_stream, 0, 3, u32be(e_closed)), [e_protocol])
	}}
	cs << Case{'http2/6.4/3', 'RST_STREAM of length 3 -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, cat(post_open(p, 1), fr(cxnet.h2_rst_stream, 0, 1, [u8(0),
			0, 0])), [e_frame_size])
	}}
	// ── 6.5 SETTINGS ──
	cs << Case{'http2/6.5/1', 'SETTINGS ACK with a payload -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, cxnet.h2_flag_ack, 0, setting(cxnet.h2_settings_initial_window_size,
			100)), [e_frame_size])
	}}
	cs << Case{'http2/6.5/2', 'SETTINGS on a stream -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 1, setting(cxnet.h2_settings_initial_window_size,
			100)), [e_protocol])
	}}
	cs << Case{'http2/6.5/3', 'SETTINGS of length 3 -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 0, [u8(0), 3, 0]), [e_frame_size])
	}}
	// ── 6.5.2 defined SETTINGS parameters ──
	cs << Case{'http2/6.5.2/1', 'SETTINGS_ENABLE_PUSH = 2 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_enable_push,
			2)), [e_protocol])
	}}
	cs << Case{'http2/6.5.2/2', 'SETTINGS_INITIAL_WINDOW_SIZE = 2^31 -> FLOW_CONTROL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_initial_window_size,
			u32(1) << 31)), [e_flow])
	}}
	cs << Case{'http2/6.5.2/3', 'SETTINGS_MAX_FRAME_SIZE = 16383 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_max_frame_size,
			16383)), [e_protocol])
	}}
	cs << Case{'http2/6.5.2/4', 'SETTINGS_MAX_FRAME_SIZE = 2^24 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_max_frame_size,
			u32(1) << 24)), [e_protocol])
	}}
	cs << Case{'http2/6.5.2/5', 'an unknown SETTINGS id is ignored', fn (p int) (bool, string) {
		return sent_alive(p, fr(cxnet.h2_settings, 0, 0, setting(0xff, 1)))
	}}
	// ── 6.5.3 settings synchronization ──
	cs << Case{'http2/6.5.3/1', 'several INITIAL_WINDOW_SIZE values apply in order', fn (p int) (bool, string) {
		mut c := hc_open(p, cat(setting(cxnet.h2_settings_initial_window_size, 100), setting(cxnet.h2_settings_initial_window_size,
			1))) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r := c.response(1, 1, 300 * time.millisecond)
		if r.problem != '' {
			return false, r.problem
		}
		return r.data.len == 1, '${r.data.len} DATA octets under a 1-octet window'
	}}
	cs << Case{'http2/6.5.3/2', 'SETTINGS without ACK is ACKed', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_enable_push, 0))) or {
			return false, '${err}'
		}
		deadline := time.now().add(hc_wait)
		for {
			f := c.next(deadline) or { return false, 'no SETTINGS ACK' }
			if f.typ == cxnet.h2_settings && f.has_flag(cxnet.h2_flag_ack) {
				return f.payload.len == 0, 'SETTINGS ACK'
			}
		}
		return false, ''
	}}
	// ── 6.7 PING ──
	cs << Case{'http2/6.7/1', 'PING is answered with an ACK of the same payload', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		return c.alive()
	}}
	cs << Case{'http2/6.7/2', 'a PING ACK is not answered', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		odd := [u8(9), 9, 9, 9, 9, 9, 9, 9]
		c.send(fr(cxnet.h2_ping, cxnet.h2_flag_ack, 0, odd)) or { return false, '${err}' }
		ok, d := c.alive()
		if !ok {
			return false, d
		}
		for f in c.frames {
			if f.typ == cxnet.h2_ping && f.payload == odd {
				return false, 'the ACK was answered'
			}
		}
		return true, 'no answer to the ACK'
	}}
	cs << Case{'http2/6.7/3', 'PING on a stream -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_ping, 0, 1, [u8(0), 0, 0, 0, 0, 0, 0, 0]), [
			e_protocol,
		])
	}}
	cs << Case{'http2/6.7/4', 'PING of length 6 -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_ping, 0, 0, [u8(0), 0, 0, 0, 0, 0]), [
			e_frame_size,
		])
	}}
	// ── 6.8 GOAWAY ──
	cs << Case{'http2/6.8/1', 'GOAWAY on a stream -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_goaway, 0, 1, cat(u32be(0), u32be(e_no))),
			[e_protocol])
	}}
	// ── 6.9 WINDOW_UPDATE ──
	cs << Case{'http2/6.9/1', 'connection WINDOW_UPDATE of 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_window_update, 0, 0, u32be(0)), [e_protocol])
	}}
	cs << Case{'http2/6.9/2', 'stream WINDOW_UPDATE of 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_stream_error(p, cat(post_open(p, 1), fr(cxnet.h2_window_update, 0, 1, u32be(0))),
			1, [e_protocol])
	}}
	cs << Case{'http2/6.9/3', 'WINDOW_UPDATE of length 3 -> FRAME_SIZE_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_window_update, 0, 0, [u8(0), 0, 1]), [
			e_frame_size,
		])
	}}
	// ── 6.9.1 the flow-control window ──
	cs << Case{'http2/6.9.1/1', 'INITIAL_WINDOW_SIZE 1: the server sends one octet', fn (p int) (bool, string) {
		mut c := hc_open(p, setting(cxnet.h2_settings_initial_window_size, 1)) or {
			return false, '${err}'
		}
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r := c.response(1, 1, 300 * time.millisecond)
		if r.problem != '' {
			return false, r.problem
		}
		return r.data.len == 1 && r.frames.len == 1, '${r.frames.len} DATA frames, ${r.data.len} octets'
	}}
	cs << Case{'http2/6.9.1/2', 'connection window over 2^31-1 -> FLOW_CONTROL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, cat(fr(cxnet.h2_window_update, 0, 0, u32be(0x7fffffff)),
			fr(cxnet.h2_window_update, 0, 0, u32be(0x7fffffff))), [e_flow])
	}}
	cs << Case{'http2/6.9.1/3', 'stream window over 2^31-1 -> FLOW_CONTROL_ERROR', fn (p int) (bool, string) {
		return sent_stream_error(p, cat(post_open(p, 1), fr(cxnet.h2_window_update, 0, 1, u32be(0x7fffffff)),
			fr(cxnet.h2_window_update, 0, 1, u32be(0x7fffffff))), 1, [e_flow])
	}}
	// ── 6.9.2 initial window size ──
	cs << Case{'http2/6.9.2/1', 'INITIAL_WINDOW_SIZE raised after HEADERS releases DATA', fn (p int) (bool, string) {
		mut c := hc_open(p, setting(cxnet.h2_settings_initial_window_size, 0)) or {
			return false, '${err}'
		}
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r0 := c.response(1, 0, 0) // the HEADERS
		if r0.problem != '' || r0.status != '200' {
			return false, 'HEADERS: ${r0.problem} ${r0.status}'
		}
		c.send(fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_initial_window_size,
			1))) or { return false, '${err}' }
		r := c.response(1, 1, 300 * time.millisecond)
		if r.problem != '' {
			return false, r.problem
		}
		return r.data.len == 1, '${r.data.len} DATA octets after the window opened to 1'
	}}
	cs << Case{'http2/6.9.2/2', 'a negative stream window is honoured', fn (p int) (bool, string) {
		mut c := hc_open(p, setting(cxnet.h2_settings_initial_window_size, 3)) or {
			return false, '${err}'
		}
		defer {
			c.close()
		}
		c.send(get_on(p, 1)) or { return false, '${err}' }
		r := c.response(1, 3, 300 * time.millisecond)
		if r.problem != '' || r.data.len != 3 {
			return false, 'first: ${r.problem} ${r.data.len} octets'
		}
		// window 3 - 3 = 0; to 2: -1; a WINDOW_UPDATE of 2 leaves room for one
		c.send(cat(fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_initial_window_size,
			2)), fr(cxnet.h2_window_update, 0, 1, u32be(2)))) or { return false, '${err}' }
		r2 := c.response(1, 1, 300 * time.millisecond)
		if r2.problem != '' {
			return false, r2.problem
		}
		return r2.data.len == 1, '${r2.data.len} octets with a window of 1'
	}}
	cs << Case{'http2/6.9.2/3', 'INITIAL_WINDOW_SIZE over 2^31-1 -> FLOW_CONTROL_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, fr(cxnet.h2_settings, 0, 0, setting(cxnet.h2_settings_initial_window_size,
			u32(1) << 31)), [e_flow])
	}}
	// ── 6.10 CONTINUATION ──
	cs << Case{'http2/6.10/1', 'HEADERS + several CONTINUATION frames', fn (p int) (bool, string) {
		return sent_response(p, []u8{}, fn (c &HC) []u8 {
			b := c.get()
			return cat(hdrs(1, es, b[..3]), fr(cxnet.h2_continuation, 0, 1, b[3..8]), fr(cxnet.h2_continuation,
				eh, 1, b[8..]))
		}, 1, '200')
	}}
	cs << Case{'http2/6.10/2', 'CONTINUATION then a non-CONTINUATION frame -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		b := c.get()
		return sent_conn_error(p, cat(hdrs(1, es, b[..3]), fr(cxnet.h2_continuation, 0, 1,
			b[3..]), fr(cxnet.h2_data, es, 1, 'test'.bytes())), [e_protocol])
	}}
	cs << Case{'http2/6.10/3', 'CONTINUATION on stream 0 -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		b := c.get()
		return sent_conn_error(p, cat(hdrs(1, es, b[..3]), fr(cxnet.h2_continuation, eh, 0,
			b[3..])), [e_protocol])
	}}
	cs << Case{'http2/6.10/4', 'CONTINUATION after HEADERS with END_HEADERS -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(post_open(p, 1), fr(cxnet.h2_continuation, eh, 1, lit('x-a',
			'b'))), [e_protocol])
	}}
	cs << Case{'http2/6.10/5', 'CONTINUATION after a CONTINUATION with END_HEADERS -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		b := c.get()
		return sent_conn_error(p, cat(hdrs(1, 0, b[..3]), fr(cxnet.h2_continuation, eh, 1, b[3..]),
			fr(cxnet.h2_continuation, eh, 1, lit('x-a', 'b'))), [e_protocol])
	}}
	cs << Case{'http2/6.10/6', 'CONTINUATION after DATA -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_conn_error(p, cat(post_open(p, 1), fr(cxnet.h2_data, 0, 1, 'test'.bytes()),
			fr(cxnet.h2_continuation, eh, 1, lit('x-a', 'b'))), [e_protocol])
	}}
	// ── 7 error codes ──
	cs << Case{'http2/7/1', 'GOAWAY with an unknown error code is not an error', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(fr(cxnet.h2_goaway, 0, 0, cat(u32be(0), u32be(0xff)))) or { return false, '${err}' }
		// the client is going away; the server must not answer with an error
		deadline := time.now().add(500 * time.millisecond)
		for {
			f := c.next(deadline) or { break }
			if f.typ == cxnet.h2_goaway && code_of(f.payload, 4) != e_no {
				return false, 'GOAWAY 0x${code_of(f.payload, 4):x}'
			}
		}
		return true, 'no error answer'
	}}
	cs << Case{'http2/7/2', 'RST_STREAM with an unknown error code is not an error', fn (p int) (bool, string) {
		return sent_alive(p, cat(post_open(p, 1), fr(cxnet.h2_rst_stream, 0, 1, u32be(0xff))))
	}}
	// ── 8.1 HTTP request/response exchange ──
	cs << Case{'http2/8.1/1', 'a second HEADERS without END_STREAM -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		return sent_stream_error(p, cat(post_open(p, 1), fr(cxnet.h2_data, 0, 1, 'test'.bytes()),
			hdrs(1, eh, lit('x-trailer', 'end'))), 1, [e_protocol])
	}}
	// ── 8.1.2 HTTP header fields ──
	cs << Case{'http2/8.1.2/1', 'an upper-case field name -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, hdrs(1, eh | es, cat(c.get(), lit('X-TEST', 'ok'))), 1,
			[e_protocol])
	}}
	cs << Case{'http2/8.1.2.1/1', 'an unknown pseudo-header -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, hdrs(1, eh | es, cat(c.get(), lit(':test', 'ok'))), 1,
			[e_protocol])
	}}
	cs << Case{'http2/8.1.2.1/2', 'a response pseudo-header in a request -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, hdrs(1, eh | es, cat(c.get(), lit(':status', '200'))),
			1, [e_protocol])
	}}
	cs << Case{'http2/8.1.2.1/3', 'a pseudo-header in trailers -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, cat(hdrs(1, eh, c.req('POST', '/')), fr(cxnet.h2_data,
			0, 1, 'test'.bytes()), hdrs(1, eh | es, lit(':method', 'POST'))), 1, [e_protocol])
	}}
	cs << Case{'http2/8.1.2.1/4', 'a pseudo-header after a regular field -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		mut b := lit(':method', 'GET')
		b << lit(':scheme', 'https')
		b << lit('x-a', 'b')
		b << lit(':path', '/')
		b << lit(':authority', '127.0.0.1:${c.port}')
		return sent_stream_error(p, hdrs(1, eh | es, b), 1, [e_protocol])
	}}
	cs << Case{'http2/8.1.2.2/1', 'a connection-specific field -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, hdrs(1, eh | es, cat(c.get(), lit('connection', 'keep-alive'))),
			1, [e_protocol])
	}}
	cs << Case{'http2/8.1.2.2/2', 'TE other than `trailers` -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, hdrs(1, eh | es, cat(c.get(), lit('te', 'trailers, deflate'))),
			1, [e_protocol])
	}}
	// ── 8.1.2.3 request pseudo-header fields ──
	pseudo_case := fn (p int, fields [][]string) (bool, string) {
		mut b := []u8{}
		for f in fields {
			b << lit(f[0], f[1])
		}
		return sent_stream_error(p, hdrs(1, eh | es, b), 1, [e_protocol])
	}
	cs << Case{'http2/8.1.2.3/1', 'an empty :path -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':method', 'GET'], [':scheme', 'https'], [':path', ''],
			[':authority', 'a']])
	}}
	cs << Case{'http2/8.1.2.3/2', 'no :method -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':scheme', 'https'], [':path', '/'], [':authority', 'a']])
	}}
	cs << Case{'http2/8.1.2.3/3', 'no :scheme -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':method', 'GET'], [':path', '/'], [':authority', 'a']])
	}}
	cs << Case{'http2/8.1.2.3/4', 'no :path -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':method', 'GET'], [':scheme', 'https'], [':authority', 'a']])
	}}
	cs << Case{'http2/8.1.2.3/5', 'a duplicated :method -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':method', 'GET'], [':method', 'GET'], [':scheme', 'https'],
			[':path', '/'], [':authority', 'a']])
	}}
	cs << Case{'http2/8.1.2.3/6', 'a duplicated :scheme -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':method', 'GET'], [':scheme', 'https'], [':scheme', 'https'],
			[':path', '/'], [':authority', 'a']])
	}}
	cs << Case{'http2/8.1.2.3/7', 'a duplicated :path -> PROTOCOL_ERROR', fn [pseudo_case] (p int) (bool, string) {
		return pseudo_case(p, [[':method', 'GET'], [':scheme', 'https'], [':path', '/'],
			[':path', '/'], [':authority', 'a']])
	}}
	// ── 8.1.2.6 malformed requests and responses ──
	cs << Case{'http2/8.1.2.6/1', 'content-length disagreeing with one DATA frame -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, cat(hdrs(1, eh, cat(c.req('POST', '/'), lit('content-length',
			'1'))), fr(cxnet.h2_data, es, 1, 'test'.bytes())), 1, [e_protocol])
	}}
	cs << Case{'http2/8.1.2.6/2', 'content-length disagreeing with several DATA frames -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, cat(hdrs(1, eh, cat(c.req('POST', '/'), lit('content-length',
			'1'))), fr(cxnet.h2_data, 0, 1, 'test'.bytes()), fr(cxnet.h2_data, es, 1, 'test'.bytes())),
			1, [e_protocol])
	}}
	// ── 8.2 server push ──
	cs << Case{'http2/8.2/1', 'a client PUSH_PROMISE -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		mut b := u32be(2)
		b << c.get()
		return sent_conn_error(p, cat(post_open(p, 1), fr(hc_push_promise, eh, 1, b)), [
			e_protocol,
		])
	}}
	// ── hpack ──
	cs << Case{'hpack/2.3.3/1', 'an indexed field past the table -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, hdrs(1, eh | es, [u8(0x82), 0x87, 0x84, 0xff, 0x0a]), [
			e_compression,
		])
	}}
	cs << Case{'hpack/2.3.3/2', 'a literal naming an index past the table -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		mut b := [u8(0x82), 0x87, 0x84, 0x7f, 0x0a]
		b << hc_str('x')
		return sent_conn_error(p, hdrs(1, eh | es, b), [e_compression])
	}}
	cs << Case{'hpack/4.2/1', 'a table size update over SETTINGS_HEADER_TABLE_SIZE -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		mut b := []u8{}
		hc_int(mut b, 4097, 5, 0x20)
		b << [u8(0x82), 0x87, 0x84]
		return sent_conn_error(p, hdrs(1, eh | es, b), [e_compression])
	}}
	cs << Case{'hpack/4.2/2', 'a table size update after a field -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, hdrs(1, eh | es, [u8(0x82), 0x20, 0x87, 0x84]), [e_compression])
	}}
	cs << Case{'hpack/5.2/1', 'Huffman string containing EOS -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		// x-a: <EOS (30 ones) + 2 ones of padding>
		mut b := [u8(0x82), 0x87, 0x84, 0x00]
		b << hc_str('x-a')
		b << [u8(0x84), 0xff, 0xff, 0xff, 0xff]
		return sent_conn_error(p, hdrs(1, eh | es, b), [e_compression])
	}}
	cs << Case{'hpack/5.2/2', 'Huffman padding over 7 bits -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		// 'a' = 00011 (5 bits) + 11 ones of padding
		mut b := [u8(0x82), 0x87, 0x84, 0x00]
		b << hc_str('x-a')
		b << [u8(0x82), 0x1f, 0xff]
		return sent_conn_error(p, hdrs(1, eh | es, b), [e_compression])
	}}
	cs << Case{'hpack/5.2/3', 'Huffman padding not the EOS prefix -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		// 'a' = 00011 + 000 padding
		mut b := [u8(0x82), 0x87, 0x84, 0x00]
		b << hc_str('x-a')
		b << [u8(0x81), 0x18]
		return sent_conn_error(p, hdrs(1, eh | es, b), [e_compression])
	}}
	cs << Case{'hpack/6.1/1', 'indexed field of index 0 -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		return sent_conn_error(p, hdrs(1, eh | es, [u8(0x82), 0x87, 0x84, 0x80]), [e_compression])
	}}
	cs << Case{'hpack/6.3/1', 'a table size update over the maximum -> COMPRESSION_ERROR', fn (p int) (bool, string) {
		mut b := []u8{}
		hc_int(mut b, 1 << 20, 5, 0x20)
		b << [u8(0x82), 0x87, 0x84]
		return sent_conn_error(p, hdrs(1, eh | es, b), [e_compression])
	}}
	// ── beyond h2spec: the bounds a public server needs ──
	cs << Case{'cx/1', 'an HPACK bomb (indexed references past SETTINGS_MAX_HEADER_LIST_SIZE) is refused', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		mut max := 65536
		for s in c.srv {
			if s.id == cxnet.h2_settings_max_header_list_size {
				max = int(s.value)
			}
		}
		// one 4,000-octet entry in the dynamic table, then 16,000 one-octet
		// references to it: 16 KB on the wire, 64 MB decoded
		mut b := [u8(0x82), 0x87, 0x84]
		b << lit(':authority', '127.0.0.1:${c.port}')
		b << u8(0x40)
		b << hc_str('x-big')
		b << hc_str('v'.repeat(4000))
		for _ in 0 .. 16000 {
			b << u8(0xbe)
		}
		_ = max
		c.send(hdrs(1, eh | es, b)) or { return false, '${err}' }
		deadline := time.now().add(hc_wait)
		for {
			f := c.next(deadline) or {
				return c.eof, if c.eof { 'closed' } else { 'no answer' }
			}
			if f.typ == cxnet.h2_goaway {
				return true, 'GOAWAY 0x${code_of(f.payload, 4):x}'
			}
			if f.typ == cxnet.h2_rst_stream && f.stream_id == 1 {
				return true, 'RST_STREAM 0x${code_of(f.payload, 0):x}'
			}
			if f.typ == cxnet.h2_headers && f.stream_id == 1 {
				hs := c.dec.decode(cxnet.h2_headers_block(f)) or { return false, 'undecodable' }
				for h in hs {
					if h.name == ':status' {
						return h.value == '431', ':status ${h.value}'
					}
				}
			}
		}
		return false, ''
	}}
	cs << Case{'cx/2', 'padded DATA returns its whole length to the flow-control window', fn (p int) (bool, string) {
		// 260 padded DATA frames of 257 octets (pad length, 1 data, 255 padding)
		// exceed the 65,535 default stream window unless padding is re-credited
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(post_open(p, 1)) or { return false, '${err}' }
		mut pad := [u8(255), 0x61]
		pad << []u8{len: 255}
		for i in 0 .. 260 {
			fl := if i == 259 { es | cxnet.h2_flag_padded } else { cxnet.h2_flag_padded }
			c.send(fr(cxnet.h2_data, fl, 1, pad)) or { return false, '${err}' }
		}
		r := c.response(1, -1, 0)
		if r.problem != '' {
			return false, r.problem
		}
		return r.status == '200', ':status ${r.status}'
	}}
	cs << Case{'cx/4', 'a field value with CR/LF (an h1 smuggling shape) -> PROTOCOL_ERROR', fn (p int) (bool, string) {
		c := HC{
			port: p
		}
		return sent_stream_error(p, hdrs(1, eh | es, cat(c.get(), lit('x-a', 'b\r\nx-injected: 1'))),
			1, [e_protocol])
	}}
	cs << Case{'cx/5', 'the connection survives a stream error', fn (p int) (bool, string) {
		mut c := hc_open(p, []u8{}) or { return false, '${err}' }
		defer {
			c.close()
		}
		c.send(hdrs(1, eh | es, cat(c.get(), lit('X-UPPER', '1')))) or { return false, '${err}' }
		ok, d := c.stream_error(1, [e_protocol])
		if !ok {
			return false, 'stream 1: ${d}'
		}
		c.send(get_on(p, 3)) or { return false, '${err}' }
		r := c.response(3, -1, 0)
		if r.problem != '' {
			return false, 'stream 3: ${r.problem}'
		}
		return r.status == '200' && r.data.bytestr() == hc_body, 'stream 3 :status ${r.status}'
	}}
	return cs
}

// The default server: TLS terminated on the picoev reactors, an h2
// connection handed to its own h2 thread once the handshake is done
// (cx-platform-xap#20 slice B).
fn test_h2_conformance() {
	run_h2_conformance('')
}

// The same cases on the thread-per-connection path (CX_TLS_REACTOR=0).
fn test_h2_conformance_threaded() {
	run_h2_conformance('CX_TLS_REACTOR=0')
}

fn run_h2_conformance(env string) {
	port, pid := hc_start_server_env(env)
	defer {
		hc_stop_server(pid)
	}
	if port == 0 {
		return
	}
	only := os.getenv('H2CONF_ONLY')
	mut failed := []string{}
	mut passed := 0
	cases := h2conf_cases()
	for cs in cases {
		if only != '' && !cs.id.starts_with(only) {
			continue
		}
		ok, detail := cs.run(port)
		println('h2conf ${cs.id} ${if ok { 'PASS' } else { 'FAIL' }} ${cs.desc}: ${detail}')
		if ok {
			passed++
		} else {
			failed << '${cs.id} (${detail})'
		}
		if !hc_pid_alive(pid) {
			failed << 'the server died after ${cs.id}'
			break
		}
	}
	println('h2conf [${env}] ${passed}/${passed + failed.len} passed')
	assert failed.len == 0, 'h2 conformance failures [${env}]:\n  ' + failed.join('\n  ')
}

// ── cx-platform-net#18: the handshake has its own budget ────────────────────
//
// hc_slow_relay accepts ONE client on an ephemeral port, dials the server and
// pumps both ways, holding the server's FIRST flight (ServerHello..Done) for
// `delay` — a server slowed by a loaded box, which is what the loop's ticks saw:
// a handshake round trip past the 50 ms frame-read tick failed the dial with
// MBEDTLS_ERR_SSL_TIMEOUT (-26624) before a single h2 byte moved.
fn hc_slow_relay(upstream int, delay time.Duration) !int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := (l.addr()!).port()!
	spawn hc_relay_run(mut l, upstream, delay)
	return port
}

fn hc_relay_run(mut l net.TcpListener, upstream int, delay time.Duration) {
	mut down := l.accept() or { return }
	l.close() or {}
	mut up := net.dial_tcp('127.0.0.1:${upstream}') or {
		down.close() or {}
		return
	}
	spawn hc_relay_pump(mut down, mut up, time.Duration(0))
	hc_relay_pump(mut up, mut down, delay)
}

fn hc_relay_pump(mut from net.TcpConn, mut to net.TcpConn, first_delay time.Duration) {
	mut buf := []u8{len: 16384}
	mut first := true
	for {
		n := from.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		if first && first_delay > 0 {
			time.sleep(first_delay)
		}
		first = false
		to.write(buf[..n]) or { break }
	}
	from.close() or {}
	to.close() or {}
}

fn test_h2_conformance_dial_rides_a_slow_handshake() {
	port, pid := hc_start_server()
	defer {
		hc_stop_server(pid)
	}
	if port == 0 {
		return
	}
	rp := hc_slow_relay(port, 300 * time.millisecond) or {
		assert false, 'relay: ${err}'
		return
	}
	mut c := hc_open(rp, []u8{}) or {
		assert false, 'a server whose first flight takes 300 ms failed the dial (the handshake rode the 50 ms frame-read tick): ${err}'
		return
	}
	defer {
		c.close()
	}
	c.send(get_on(rp, 1)) or {
		assert false, '${err}'
		return
	}
	r := c.response(1, -1, 0)
	assert r.problem == '' && r.status == '200', 'GET over the slow relay: ${r.status} ${r.problem}'
}

// cx-platform-net#18: a port a NEIGHBOUR's server answers is not our server
// up. A listener held by this test process, and a live child of ours that
// never binds (it stands for a server that lost the bind): the wait must not
// adopt the neighbour. RED before hc_listener_is: the dial alone said "up".
fn test_wait_listener_never_adopts_a_neighbours_port() {
	// the child first: a child forked after the listen would inherit the
	// listening descriptor and BE one of its holders
	pid := os.execute('sleep 2 >/dev/null 2>&1 & echo \$!').output.trim_space()
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or {
		assert false, 'listen: ${err}'
		return
	}
	defer {
		l.close() or {}
	}
	port := (l.addr() or { panic(err) }).port() or { panic(err) }
	assert !hc_wait_listener(pid, port), 'the wait adopted a neighbour listening on ${port} while our pid ${pid} never bound'
}
