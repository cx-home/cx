// http_remote_addr_test.v — cx-platform-xap#22 slice 1: every serve path puts
// the peer's address on the server-received [request] as `remote-addr` — the
// address the server's own socket sees ("<ip>:<port>"), the key the per-IP
// inbound limit reads. One cx server, the same handler on a cleartext and a
// TLS bind plus a directive [?http-service] resource; the V side reads the
// answer over cleartext h1, TLS h1 and h2 and checks it names 127.0.0.1 and
// the client socket's own port.
module main

import net
import net.mbedtls
import os
import time
import cxnet
import testenv

const ra_cert = '-----BEGIN CERTIFICATE-----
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

const ra_key = '-----BEGIN RSA PRIVATE KEY-----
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
-----END RSA PRIVATE KEY-----
'

fn ra_write(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic(err) }
	return p
}

fn ra_alive(pid string) bool {
	return pid != '' && os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

fn ra_wait(pid string, port int) bool {
	deadline := time.now().add(20 * time.second)
	for time.now() < deadline {
		if !ra_alive(pid) {
			return false
		}
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		c.close() or {}
		if !ra_listener_is(pid, port) {
			// a neighbour answers on this port: ours is still starting, or
			// lost the bind and exits (the pid check above ends the wait)
			time.sleep(50 * time.millisecond)
			continue
		}
		return true
	}
	return false
}

// ra_listener_is: the listener on `port` is `pid`'s, read back from the OS
// (lsof, else ss — the shape test_real_socket_omitted_host_binds_loopback in
// cx-platform-net reads it with). Concurrent suites salt ports into bands that
// overlap, and the loop runs the socket suites side by side: a readiness probe
// that any listener answered adopted a neighbour's server while ours had lost
// the bind (cx-platform-net#18, cx-platform-xap#24). With neither tool on the
// box the dial alone decides, as before.
fn ra_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

// ra_local_port: the client socket's own port, as the server must report it
fn ra_local_port(fd int) int {
	a := net.addr_from_socket_handle(fd)
	s := a.str()
	return s.all_after_last(':').int()
}

fn test_remote_addr_on_every_serve_path() {
	cert := ra_write('ra_cert_${os.getpid()}.pem', ra_cert)
	key := ra_write('ra_key_${os.getpid()}.pem', ra_key)
	salt := int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 300)
	p1 := 42000 + salt * 3
	p2 := p1 + 1
	p3 := p1 + 2
	prog := ra_write('ra_srv_${os.getpid()}.cx', "[?lib 'cx-platform/http' as=http]
[?def peer impure (\$request) [response status=200 [body [\$string \$request@remote-addr]]]]
[?http-service [name \"ra-svc\"] [on http] [port ${p3}] [bind-host \"127.0.0.1\"]
   [resource [GET \"/peer\"] [response status=200 [body \$request@remote-addr]]]]
[\$http:serve \"tcp://127.0.0.1:${p1}\" \$peer {}]
[\$http:serve \"tls://127.0.0.1:${p2}\" \$peer {block: true, tls: {cert: \"${cert}\", key: \"${key}\"}}]
")
	log := os.join_path(os.temp_dir(), 'ra_srv_${os.getpid()}.log')
	pid := os.execute('${testenv.cx_bin()} --allow-net --allow-read ${prog} >${log} 2>&1 & echo \$!').output.trim_space()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	assert ra_wait(pid, p1) && ra_wait(pid, p2) && ra_wait(pid, p3), 'server did not start: ${os.read_file(log) or { '' }}'
	testenv.reap_with_parent(pid)
	// 1. cleartext h1, the module serve lane
	for port in [p1, p3] {
		mut c := net.dial_tcp('127.0.0.1:${port}') or { panic(err) }
		c.set_read_timeout(5 * time.second)
		path := if port == p3 { '/peer' } else { '/' }
		c.write_string('GET ${path} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n') or { panic(err) }
		mut buf := []u8{len: 4096}
		mut got := []u8{}
		for {
			n := c.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			got << buf[..n]
		}
		body := got.bytestr().all_after('\r\n\r\n')
		want := '127.0.0.1:${ra_local_port(c.sock.handle)}'
		c.close() or {}
		assert body == want, 'cleartext h1 on ${port}: remote-addr `${body}`, want `${want}`'
	}
	// 2. h1 over TLS
	mut t := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		alpn_protocols: ['http/1.1']
		read_timeout:   5 * time.second
	}) or { panic(err) }
	t.dial('127.0.0.1', p2) or { panic(err) }
	t.write('GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n'.bytes()) or { panic(err) }
	mut got := []u8{}
	mut buf := []u8{len: 4096}
	for {
		n := t.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
		// the body is complete once Content-Length octets follow the head
		head := got.bytestr().all_before('\r\n\r\n')
		if got.bytestr().contains('\r\n\r\n') {
			cl := head.to_lower().all_after('content-length:').all_before('\r\n').trim_space().int()
			if got.bytestr().all_after('\r\n\r\n').len >= cl {
				break
			}
		}
	}
	tbody := got.bytestr().all_after('\r\n\r\n')
	twant := '127.0.0.1:${ra_local_port(t.server_fd.fd)}'
	t.shutdown() or {}
	assert tbody == twant, 'TLS h1: remote-addr `${tbody}`, want `${twant}`'
	// 3. h2
	mut h := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:       false
		alpn_protocols: ['h2']
		read_timeout:   10 * time.second // the handshake's budget (cx-platform-net#18)
	}) or { panic(err) }
	h.dial('127.0.0.1', p2) or { panic(err) }
	h.set_read_timeout(100 * time.millisecond) // then the frame-read tick
	assert h.negotiated_alpn() == 'h2'
	mut wire := cxnet.h2_preface.bytes()
	wire << cxnet.h2_frame_encode(cxnet.h2_settings_frame([]cxnet.H2Setting{}))
	wire << cxnet.h2_frame_encode(cxnet.H2Frame{
		typ:       cxnet.h2_headers
		flags:     cxnet.h2_flag_end_headers | cxnet.h2_flag_end_stream
		stream_id: 1
		payload:   cxnet.hpack_encode_header_list([
			cxnet.HpackHeader{':method', 'GET'},
			cxnet.HpackHeader{':scheme', 'https'},
			cxnet.HpackHeader{':path', '/'},
			cxnet.HpackHeader{':authority', '127.0.0.1:${p2}'},
		])
	})
	h.write(wire) or { panic(err) }
	mut reader := cxnet.H2FrameReader{}
	mut data := []u8{}
	mut ended := false
	deadline := time.now().add(10 * time.second)
	for !ended && time.now() < deadline {
		n := h.read(mut buf) or { continue }
		if n <= 0 {
			break
		}
		reader.feed(buf[..n].clone())
		for {
			f := reader.next() or { break }
			if f.typ == cxnet.h2_data && f.stream_id == 1 {
				data << f.payload
				if f.has_flag(cxnet.h2_flag_end_stream) {
					ended = true
				}
			}
		}
	}
	hwant := '127.0.0.1:${ra_local_port(h.server_fd.fd)}'
	h.shutdown() or {}
	assert data.bytestr() == hwant, 'h2: remote-addr `${data.bytestr()}`, want `${hwant}`'
}
