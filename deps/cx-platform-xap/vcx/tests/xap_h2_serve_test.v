// xap_h2_serve_test.v — cx-platform-xap#20: [$xap:serve] over TLS + ALPN.
//
// A cx program serves an XAP runtime on an https:// URL with `tls:`; the V
// side is the client — a real mbedtls dial with ALPN and the platform's own
// h2 codec (cxnet's h2_frame_encode / H2FrameReader / HPACK, as net's
// http_h2_serve_test drives it). What it proves:
//   1. ALPN "h2": FIFTY /events feeds ride ONE connection as fifty streams,
//      each answered 200 text/event-stream with the current surface as its
//      first frame, and one in-process commit reaches every one of them —
//      the browser's six-connections-per-origin limit no longer bounds how
//      many pages hold a feed (xap.md §24 over http.md §13.3).
//   2. ALPN "http/1.1" over TLS: the feed is the h1 SSE stream, prelude and
//      all, and the same commit reaches it.
//   3. The URL states the transport: https:// without tls: and tls: on an
//      http:// URL are refused CXER4514 before anything binds.
//   4. Every frame carries `id: <commit_seq>`; fifty feeds reopened on a
//      second connection with `Last-Event-ID` at the current commit get no
//      re-sent surface — their first frame is the NEXT commit's — and a feed
//      resuming from an older id gets the full surface at once (the resync).
module main

import os
import net
import net.mbedtls
import time
import cxnet
import testenv
import xap as _

const x20_cert = '-----BEGIN CERTIFICATE-----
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

const x20_key = '-----BEGIN RSA PRIVATE KEY-----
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
-----END RSA PRIVATE KEY-----
'


fn x20_ports() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 49
	return 28800 + int(salt) * 2
}

fn x20_write(name string, content string) string {
	p := os.join_path(os.temp_dir(), '${name}_${os.getpid()}')
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

// the guestbook surface (the in-process emit test's feature): a commit adds
// an item, and every held feed is pushed the re-rendered surface
fn x20_prog(port int, cert string, key string) string {
	return "[?lib 'cx-platform/xap' as=xap]\n" +
		'[\$xap:component guestbook\n' +
		'  {bind: "/guestbook"\n' +
		'   emits: ([do :sign [name :string]])\n' +
		'   view: [?fn (\$gs) [panel [list [?for [in \$g \$gs] [yield [item \$g/name]]]]]]\n' +
		'   working-panel: :none}]\n' +
		'[?let [= \$rt [\$xap:run {tenant: "demo"}]]\n' +
		'      [= \$srv [\$xap:serve "https://127.0.0.1:${port}" {runtime: \$rt block: false tls: {cert: "${cert}" key: "${key}"}}]]\n' +
		'      [= \$w1 [?sleep 4s]]\n' +
		'      [= \$e [\$xap:emit \$rt [do :sign [name "Iris"]]]]\n' +
		'      [= \$w2 [?sleep 8s]]\n' +
		'      [= \$e2 [\$xap:emit \$rt [do :sign [name "Jun"]]]]\n' +
		'      [= \$w3 [?sleep 8s]]\n' +
		'  [out \$e2]]\n'
}

// x20_listener_is: the listener on `port` is `pid`'s, read back from the OS
// (lsof, else ss). x20's band (28800-28896) overlaps others the loop runs at
// the same time (cx-platform-mail's SMTP band is 28800-28895): a readiness
// probe that any listener answered adopted a neighbour's server while ours had
// lost the bind (cx-platform-xap#24). With neither tool the dial decides.
fn x20_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

fn x20_start(cert string, key string) (int, string, string) {
	return x20_start_with(fn [cert, key] (port int) string {
		return x20_prog(port, cert, key)
	})
}

fn x20_start_with(prog_of fn (int) string) (int, string, string) {
	for _ in 0 .. 6 {
		port := x20_ports()
		prog := x20_write('x20_srv.cx', prog_of(port))
		log := os.join_path(os.temp_dir(), 'x20_srv_${os.getpid()}.log')
		pid := os.execute('${testenv.cx_bin()} --allow-net --allow-clock --allow-read ${prog} >${log} 2>&1 & echo \$!').output.trim_space()
		deadline := time.now().add(15 * time.second)
		for time.now() < deadline {
			if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
				break
			}
			mut c := net.dial_tcp('127.0.0.1:${port}') or {
				time.sleep(50 * time.millisecond)
				continue
			}
			c.close() or {}
			if !x20_listener_is(pid, port) {
				// a neighbour answers on this port: ours is still starting, or
				// lost the bind and exits (the pid check above ends the wait)
				time.sleep(50 * time.millisecond)
				continue
			}
			testenv.reap_with_parent(pid)
			return port, pid, log
		}
		os.execute('kill ${pid} 2>/dev/null')
		if !(os.read_file(log) or { '' }).contains('socket error: 48') {
			assert false, 'xap h2 fixture server failed to start: ${os.read_file(log) or { '' }}'
		}
	}
	assert false, 'xap h2 fixture server found no free port'
	return 0, '', ''
}

// X20Conn is one h2 client connection and what each of its streams has read.
struct X20Conn {
mut:
	conn   &mbedtls.SSLConn = unsafe { nil }
	reader cxnet.H2FrameReader
	dec    cxnet.HpackDecoder
	status map[u32]string
	data   map[u32]string
}

fn x20_connect(port int) &X20Conn {
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		alpn_protocols: ['h2', 'http/1.1']
		read_timeout:   10 * time.second
	}) or { panic(err) }
	// the handshake gets the long timeout (a loaded box); the read loop polls
	conn.dial('127.0.0.1', port) or { panic(err) }
	conn.set_read_timeout(100 * time.millisecond)
	assert conn.negotiated_alpn() == 'h2'
	mut wire := cxnet.h2_preface.bytes()
	wire << cxnet.h2_frame_encode(cxnet.h2_settings_frame([]cxnet.H2Setting{}))
	conn.write(wire) or { panic(err) }
	// a connection-level window large enough for fifty surfaces several times
	conn.write(cxnet.h2_frame_encode(cxnet.h2_window_update(0, 8 * 1024 * 1024))) or { panic(err) }
	return &X20Conn{
		conn: conn
	}
}

fn (mut c X20Conn) open(sid u32, path string, port int, last_event_id string) {
	mut hs := [
		cxnet.HpackHeader{':method', 'GET'},
		cxnet.HpackHeader{':path', path},
		cxnet.HpackHeader{':scheme', 'https'},
		cxnet.HpackHeader{':authority', '127.0.0.1:${port}'},
	]
	if last_event_id != '' {
		hs << cxnet.HpackHeader{'last-event-id', last_event_id}
	}
	c.conn.write(cxnet.h2_frame_encode(cxnet.H2Frame{
		typ:       cxnet.h2_headers
		flags:     cxnet.h2_flag_end_headers | cxnet.h2_flag_end_stream
		stream_id: sid
		payload:   cxnet.hpack_encode_header_list(hs)
	})) or { panic(err) }
}

// pump reads for up to `ms`, folding HEADERS into status and DATA into data
// (re-granting each stream's window), and ACKs the server's SETTINGS.
fn (mut c X20Conn) pump(ms int) {
	mut buf := []u8{len: 16384}
	until := time.now().add(ms * time.millisecond)
	for time.now() < until {
		n := c.conn.read(mut buf) or { continue }
		if n <= 0 {
			return
		}
		c.reader.feed(buf[..n].clone())
		for {
			f := c.reader.next() or { break }
			if f.typ == cxnet.h2_headers {
				hdrs := c.dec.decode(f.payload) or { []cxnet.HpackHeader{} }
				for h in hdrs {
					if h.name == ':status' {
						c.status[f.stream_id] = h.value
					}
				}
			} else if f.typ == cxnet.h2_data {
				c.data[f.stream_id] = (c.data[f.stream_id] or { '' }) + f.payload.bytestr()
				c.conn.write(cxnet.h2_frame_encode(cxnet.h2_window_update(f.stream_id, u32(f.payload.len)))) or {}
			} else if f.typ == cxnet.h2_settings && !f.has_flag(cxnet.h2_flag_ack) {
				c.conn.write(cxnet.h2_frame_encode(cxnet.H2Frame{
					typ:   cxnet.h2_settings
					flags: cxnet.h2_flag_ack
				})) or {}
			}
		}
	}
}

// pump_until pumps until every stream in `sids` has read `needle` (or the
// deadline passes).
fn (mut c X20Conn) pump_until(sids []u32, needle string, secs int) {
	deadline := time.now().add(secs * time.second)
	for time.now() < deadline {
		mut got := 0
		for s in sids {
			if (c.data[s] or { '' }).contains(needle) {
				got++
			}
		}
		if got == sids.len {
			return
		}
		c.pump(200)
	}
}

// x20_ids is every `id:` a stream's frames carried, in order.
fn x20_ids(d string) []u64 {
	mut ids := []u64{}
	for line in d.split('\n') {
		if line.starts_with('id: ') {
			ids << line[4..].u64()
		}
	}
	return ids
}

fn test_fifty_feeds_ride_one_h2_connection_and_a_commit_reaches_each() {
	cert := x20_write('x20_cert.pem', x20_cert)
	key := x20_write('x20_key.pem', x20_key)
	port, pid, log := x20_start(cert, key)
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut c := x20_connect(port)
	mut sids := []u32{}
	for i in 0 .. 50 {
		sid := u32(2 * i + 1)
		sids << sid
		c.open(sid, '/events', port, '')
	}
	c.pump_until(sids, 'Iris', 20)
	srv_log := os.read_file(log) or { '' }
	mut first_id := u64(0)
	mut iris_id := u64(0)
	for s in sids {
		assert c.status[s] or { '' } == '200', 'stream ${s}: status ${c.status[s] or { 'none' }} (server log: ${srv_log})'
		d := c.data[s] or { '' }
		assert d.starts_with('id: ') && d.contains('\ndata: '), 'stream ${s}: the first frame is the surface under its commit id: ${d}'
		assert d.contains('Iris'), 'stream ${s}: the commit was not pushed to this feed: ${d}'
		ids := x20_ids(d)
		assert ids.len >= 2 && ids.last() > ids[0], 'stream ${s}: the pushed frame carries a later commit id: ${ids}'
		first_id = ids[0]
		iris_id = ids.last()
	}
	c.conn.shutdown() or {}

	// 4. the pages reconnect (a dropped connection): fifty feeds resume at the
	// commit they last read, and two resume from the surface before it
	mut r := x20_connect(port)
	mut resumed := []u32{}
	for i in 0 .. 50 {
		sid := u32(2 * i + 1)
		resumed << sid
		r.open(sid, '/events', port, '${iris_id}')
	}
	stale := [u32(201), 203]
	for sid in stale {
		r.open(sid, '/events', port, '${first_id}')
	}
	r.pump_until(stale, 'Iris', 10)
	for s in stale {
		d := r.data[s] or { '' }
		assert r.status[s] or { '' } == '200', 'stale stream ${s}: status ${r.status[s] or { 'none' }}'
		ids := x20_ids(d)
		assert d.contains('Iris') && ids.len >= 1 && ids[0] == iris_id, 'stream ${s} resuming from ${first_id} gets the full surface at ${iris_id} at once: ${d}'
	}
	for s in resumed {
		assert r.status[s] or { '' } == '200', 'resumed stream ${s}: status ${r.status[s] or { 'none' }}'
		assert (r.data[s] or { '' }) == '', 'stream ${s} resumed at the current commit ${iris_id} and was re-sent a surface: ${r.data[s] or { '' }}'
	}
	r.pump_until(resumed, 'Jun', 20)
	for s in resumed {
		d := r.data[s] or { '' }
		ids := x20_ids(d)
		assert d.contains('Jun') && ids.len >= 1 && ids[0] > iris_id, 'stream ${s}: its first frame after resuming is the next commit: ${d}'
	}
	r.conn.shutdown() or {}
}

// The server commits Iris 4 s after serve and Jun 8 s later, and lives 20 s.
// curl runs up to 20 s and its exit status lands in the capture: on a loaded
// loop (4 of 9 ticks 10-10/10-11 read the feed at `id: 0` only, never
// reproduced at a quiet or a 65-load box across ~500 timed trials) the old
// 8 s curl / 12 s poll could not tell a push that never came from a curl that
// gave up first, and the server log was not printed. Now a red says which:
// curl-rc=28 is curl's own deadline (the push was late or never sent),
// another rc is the server ending the feed early.
fn test_a_tls_http1_feed_is_the_sse_stream_and_is_pushed() {
	if os.execute('which curl').exit_code != 0 {
		eprintln('SKIP: curl not available')
		return
	}
	cert := x20_write('x20_cert1.pem', x20_cert)
	key := x20_write('x20_key1.pem', x20_key)
	port, pid, log := x20_start(cert, key)
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	cap := os.join_path(os.temp_dir(), 'x20_h1_${os.getpid()}.cap')
	t0 := time.now()
	os.execute('(curl -skN --http1.1 -i --max-time 20 https://127.0.0.1:${port}/events; echo "[curl-rc=\$?]") >${cap} 2>&1 &')
	mut got := ''
	for _ in 0 .. 110 {
		got = os.read_file(cap) or { '' }
		if got.contains('Iris') || got.contains('[curl-rc=') {
			break
		}
		time.sleep(200 * time.millisecond)
	}
	waited := time.since(t0).milliseconds()
	assert got.contains('HTTP/1.1 200'), got
	assert got.to_lower().contains('content-type: text/event-stream'), got
	assert got.contains('Iris'), 'the commit was not pushed to the TLS h1 feed within ${waited} ms: ${got} (server log: ${os.read_file(log) or { '' }})'
}

// cx-platform-xap#24 (the loop's 4f5d644ab tick): the feed's first frame is
// rendered on the dispatch at commit N, and the listener subscribes the feed
// AFTER the render returns. A commit that lands in between was pushed to the
// subscriber set without this feed (with no other subscriber, not pushed at
// all), so the feed sat on commit N until the next commit. Here the view burns
// about two seconds per render and the commit lands one second after serve,
// while the feed's first render is still running: the feed must still be
// pushed the commit. (On a box so loaded that curl arrives after the commit,
// the first frame already carries it — the case passes without the race.)
fn test_a_commit_during_the_feed_render_reaches_the_feed() {
	if os.execute('which curl').exit_code != 0 {
		eprintln('SKIP: curl not available')
		return
	}
	cert := x20_write('x20_cert3.pem', x20_cert)
	key := x20_write('x20_key3.pem', x20_key)
	port, pid, log := x20_start_with(fn [cert, key] (port int) string {
		return "[?lib 'cx-platform/xap' as=xap]\n" +
			'[\$xap:component guestbook\n' +
			'  {bind: "/guestbook"\n' +
			'   emits: ([do :sign [name :string]])\n' +
			'   view: [?fn (\$gs) [?let [= \$n [?sleep 2s]]\n' +
			'                       [panel [list [?for [in \$g \$gs] [yield [item \$g/name]]]]]]]\n' +
			'   working-panel: :none}]\n' +
			'[?let [= \$rt [\$xap:run {tenant: "demo"}]]\n' +
			'      [= \$srv [\$xap:serve "https://127.0.0.1:${port}" {runtime: \$rt block: false tls: {cert: "${cert}" key: "${key}"}}]]\n' +
			'      [= \$w1 [?sleep 1s]]\n' +
			'      [= \$e [\$xap:emit \$rt [do :sign [name "Iris"]]]]\n' +
			'      [= \$w2 [?sleep 60s]]\n' +
			'  [out \$e]]\n'
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	cap := os.join_path(os.temp_dir(), 'x20_h1r_${os.getpid()}.cap')
	os.execute('curl -skN --http1.1 -i --max-time 40 https://127.0.0.1:${port}/events >${cap} 2>&1 & echo \$!')
	mut got := ''
	for _ in 0 .. 200 {
		got = os.read_file(cap) or { '' }
		if got.contains('Iris') {
			break
		}
		time.sleep(200 * time.millisecond)
	}
	assert got.contains('HTTP/1.1 200'), got
	assert got.contains('Iris'), 'the commit that landed during the feed render was never pushed to it: ${got} (server log: ${os.read_file(log) or { '' }})'
}

fn test_the_url_states_the_transport() {
	cert := x20_write('x20_cert2.pem', x20_cert)
	key := x20_write('x20_key2.pem', x20_key)
	for prog_src in [
		"[?lib 'cx-platform/xap' as=xap]\n[?let [= \$rt [\$xap:run {tenant: \"d\"}]] [out [\$string [\$xap:serve \"https://127.0.0.1:28799\" {runtime: \$rt block: false}]@code]]]\n",
		"[?lib 'cx-platform/xap' as=xap]\n[?let [= \$rt [\$xap:run {tenant: \"d\"}]] [out [\$string [\$xap:serve \"http://127.0.0.1:28799\" {runtime: \$rt block: false tls: {cert: \"${cert}\" key: \"${key}\"}}]@code]]]\n",
	] {
		p := x20_write('x20_refuse.cx', prog_src)
		r := os.execute('${testenv.cx_bin()} --allow-net --allow-read ${p}')
		assert r.output.contains('CXER4514'), r.output
	}
}
