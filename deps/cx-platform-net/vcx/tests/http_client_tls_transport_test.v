// http_client_tls_transport_test.v — the REAL-SOCKET gate for the http
// client's transport map (#1396, RULED: 1396-a §2/§3/§4).
//
// `http.md` §3.1 has always said the `tls` map is "passed verbatim to
// net"; before #1396 the client read only the top-level `verify`/`ca`
// and silently dropped the rest, so a client certificate, an SPKI pin,
// an SNI override and a proxy were all inexpressible. Those are wire
// behaviours: nothing a fixture can reach proves them, and asserting
// them in prose is how the divergence survived a release.
//
// So this lane puts a REAL mTLS listener on a real port and drives the
// real cx binary at it:
//
//   1. mtls-ok        — tls.cert + tls.key present a client certificate
//                       and the handshake completes (status 200).
//   2. mtls-no-cert   — the same dial WITHOUT them is CXER4512: the
//                       listener requires a client certificate and the
//                       handshake fails. A client that "worked" here
//                       would mean the cert was never sent.
//   3. pin-mismatch   — a wrong tls.pin is CXER4513 even though the
//                       chain verifies. The pin is additive.
//   3b. pin-match     — and the RIGHT pin, computed by openssl outside
//                       this tree, still handshakes. Without it a pin
//                       check that refused everything would pass row 3.
//   4. ssl-cert-file  — no tls.ca at all, SSL_CERT_FILE pointing at the
//                       anchor, --allow-env: the handshake completes,
//                       which it can only do if the env var was read.
//   5. ssl-cert-file-ungranted — the SAME run WITHOUT --allow-env fails,
//                       which is what makes case 4 a statement about the
//                       grant rather than about the file.
//   6. connect-tunnel — an https target through a forward proxy: the
//                       client sends CONNECT, the proxy splices, and the
//                       TLS handshake runs INSIDE the tunnel against the
//                       target's name. The interop lane's CX proxy
//                       cannot splice (no two-directions-at-once on the
//                       raw net surface), so the CONNECT half is graded
//                       here, where V threads can.
//
// Every dial uses ONE certificate as server identity, client certificate
// and trust anchor at once, so the fixture is a single PEM pair and the
// whole assertion lands on the transport plumbing rather than on a chain
// this test would have had to build. It is self-signed and CA:TRUE, with
// `localhost` and `127.0.0.1` both in the SAN — which it has to be:
// mbedTLS will not use a leaf issued by an absent CA as a trust anchor,
// and the older fixture certificate this file first borrowed (the h2
// lane's, which that lane dials with `validate: false`) is exactly that,
// so verification refused it. A pinned trust anchor with no chain to
// build is the only shape that lets `verify` stay ON — and `verify` ON
// is what makes the SSL_CERT_FILE row a statement about the environment
// variable rather than about nothing.

module main

import net
import net.mbedtls
import os
import testenv
import time

// Disjoint PID + nanosecond-salted band (28700-28798, two ports per run:
// the TLS listener and the forward proxy) so concurrent `v test
// vcx/tests/` gate processes do not collide. 28600-28698 is the h2 lane's.
fn tlt_ports() (int, int) {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 49
	base := 28700 + int(salt) * 2
	return base, base + 1
}

// tlt_pin is the lowercase SHA-256 of tlt_cert's DER SubjectPublicKeyInfo —
// what net.md §3.6 pins. Computed OUTSIDE this tree so the row compares the
// dial's digest against an independent one:
//   openssl x509 -in cert.pem -pubkey -noout \
//     | openssl pkey -pubin -outform DER | openssl dgst -sha256
const tlt_pin = '89c8e7a843a9cb31f9b50a2ff8113d3d263adb6d9d6a229e34bc4a63b521e40f'

const tlt_cert = '-----BEGIN CERTIFICATE-----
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

const tlt_key = '-----BEGIN PRIVATE KEY-----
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

// ── the mTLS listener ───────────────────────────────────────────────────
//
// `validate: true` with a `verify` trust anchor is mbedTLS's
// require-client-cert: a peer that presents none is rejected at the
// handshake, which is exactly what case 2 asserts.

struct TltServer {
mut:
	listener &mbedtls.SSLListener = unsafe { nil }
	stop     bool
}

fn tlt_serve(mut srv TltServer) {
	for !srv.stop {
		mut conn := srv.listener.accept() or { continue }
		mut buf := []u8{len: 4096}
		conn.read(mut buf) or {
			conn.shutdown() or {}
			continue
		}
		conn.write_string('HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 6\r\nConnection: close\r\n\r\nmtls\r\n') or {}
		conn.shutdown() or {}
	}
}

// ── the forward proxy (CONNECT only) ────────────────────────────────────
//
// Deliberately minimal and deliberately NOT a general proxy: it reads one
// CONNECT request head, dials the target, answers 200, and splices. The
// splice is two threads because a tunnel has two directions and a TLS
// handshake interleaves them — which is precisely why the CX lane proxy
// cannot do this and this file can.

struct TltProxy {
mut:
	port int
	stop bool
}

fn tlt_proxy(mut p TltProxy) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:${p.port}', net.ListenOptions{}) or { return }
	for !p.stop {
		mut c := l.accept() or { continue }
		spawn tlt_proxy_one(mut c)
	}
	l.close() or {}
}

fn tlt_proxy_one(mut c net.TcpConn) {
	mut head := []u8{}
	mut one := [u8(0)]
	for head.len < 8192 {
		n := c.read(mut one) or { break }
		if n <= 0 {
			break
		}
		head << one[0]
		if head.len >= 4 && head#[-4..].bytestr() == '\r\n\r\n' {
			break
		}
	}
	line := head.bytestr().all_before('\r\n')
	parts := line.split(' ')
	if parts.len < 2 || parts[0] != 'CONNECT' {
		c.write_string('HTTP/1.1 400 Bad Request\r\nContent-Length: 0\r\n\r\n') or {}
		c.close() or {}
		return
	}
	mut up := net.dial_tcp(parts[1]) or {
		c.write_string('HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n') or {}
		c.close() or {}
		return
	}
	c.write_string('HTTP/1.1 200 Connection Established\r\n\r\n') or {
		up.close() or {}
		c.close() or {}
		return
	}
	t := spawn tlt_pump(mut c, mut up)
	tlt_pump(mut up, mut c)
	t.wait()
	up.close() or {}
	c.close() or {}
}

fn tlt_pump(mut src net.TcpConn, mut dst net.TcpConn) {
	mut buf := []u8{len: 16384}
	for {
		n := src.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		dst.write(buf[..n]) or { break }
	}
}

// ── the driver ──────────────────────────────────────────────────────────

fn tlt_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('tlt: cannot write ${p}: ${err}') }
	return p
}

// tlt_run writes a one-line cx program, runs it under the given grants
// and environment, and returns its trimmed output. The program prints
// either the status or the err code — both are one token, so a row reads
// as one comparison.
fn tlt_run(tag string, env_prefix string, grants string, expr string) string {
	src := "[?lib 'cx-stdlib/http-client' as=http]\n" + '[?fallback [\$string [\$http:status ' + expr +
		']]\n' + '  [recover-with [\$string \$err/@code]]]\n'
	prog := tlt_tmp('tlt_${tag}_${os.getpid()}.cx', src)
	r := os.execute('${env_prefix}${testenv.cx_bin()} ${grants} ${prog}')
	os.rm(prog) or {}
	// A STRING value renders as its quoted image, and both branches above
	// produce one; the quotes are the renderer's, not the answer's, so the
	// row compares the token itself.
	return r.output.trim_space().trim('\'')
}

fn test_http_client_tls_transport() {
	cert_pem := tlt_cert
	key_pem := tlt_key
	ca_file := tlt_tmp('tlt_ca_${os.getpid()}.pem', cert_pem)

	tls_port, proxy_port := tlt_ports()
	// A `spawn`ed function may not take a mutable NON-reference argument,
	// so both the listener and the proxy live behind a pointer.
	mut srv := &TltServer{}
	srv.listener = mbedtls.new_ssl_listener('127.0.0.1:${tls_port}', mbedtls.SSLConnectConfig{
		cert:                   cert_pem
		cert_key:               key_pem
		validate:               true // require-client-cert (mTLS)
		verify:                 cert_pem
		in_memory_verification: true
	}) or {
		assert false, 'tlt: cannot bind the mTLS listener on ${tls_port}: ${err}'
		return
	}
	spawn tlt_serve(mut srv)
	mut pxy := &TltProxy{
		port: proxy_port
	}
	spawn tlt_proxy(mut pxy)
	defer {
		srv.stop = true
		pxy.stop = true
	}
	// Both listeners up before any dial — a refused connect would read as
	// a transport failure and blame the wrong half.
	for _ in 0 .. 100 {
		mut a := net.dial_tcp('127.0.0.1:${tls_port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		a.close() or {}
		mut b := net.dial_tcp('127.0.0.1:${proxy_port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		b.close() or {}
		break
	}

	// The listener binds the IPv4 loopback LITERAL, so the URL names it
	// too: `localhost` resolves to ::1 first on this platform and the dial
	// would answer CXER4506 against a listener that is demonstrably up.
	// The certificate is issued to `localhost`, which is what makes the
	// `server-name` override load-bearing here rather than decorative —
	// SNI and the verified name are both taken from it.
	url := 'https://127.0.0.1:${tls_port}/'
	grants := '--allow-net=127.0.0.1:${tls_port}'
	ca := '"""${cert_pem}"""'
	crt := '"""${cert_pem}"""'
	k := '"""${key_pem}"""'

	// 1. the client certificate is PRESENTED and the handshake completes.
	ok := tlt_run('mtlsok', '', grants, "[\$http:get '${url}' {tls: {ca: ${ca}, cert: ${crt}, key: ${k}, server-name: 'localhost'}}]")
	assert ok == '200', 'mtls-ok: expected 200, got "${ok}"'

	// 2. …and without it the listener refuses the handshake.
	nocert := tlt_run('nocert', '', grants, "[\$http:get '${url}' {tls: {ca: ${ca}, server-name: 'localhost'}}]")
	assert nocert == 'cx-err:CXER4512', 'mtls-no-cert: expected CXER4512, got "${nocert}"'

	// 3. a wrong SPKI pin refuses a chain that otherwise verifies.
	badpin := tlt_run('badpin', '', grants, "[\$http:get '${url}' {tls: {ca: ${ca}, cert: ${crt}, key: ${k}, server-name: 'localhost', pin: '0000000000000000000000000000000000000000000000000000000000000000'}}]")
	assert badpin == 'cx-err:CXER4513', 'pin-mismatch: expected CXER4513, got "${badpin}"'

	// 4. SSL_CERT_FILE supplies the anchor — no tls.ca anywhere in the call.
	envok := tlt_run('envca', 'SSL_CERT_FILE=${ca_file} ', grants + ' --allow-env',
		"[\$http:get '${url}' {tls: {cert: ${crt}, key: ${k}, server-name: 'localhost'}}]")
	assert envok == '200', 'ssl-cert-file: expected 200, got "${envok}"'

	// 5. …and the SAME run without the grant does not read it. Which code
	//    comes back depends on whether the box has a platform trust store
	//    at all (CXER4512 either way when it does not); what must NOT
	//    happen is a 200, because that would mean the env var was read
	//    without the grant.
	envdenied := tlt_run('envdenied', 'SSL_CERT_FILE=${ca_file} ', grants,
		"[\$http:get '${url}' {tls: {cert: ${crt}, key: ${k}, server-name: 'localhost'}}]")
	assert envdenied != '200', 'ssl-cert-file-ungranted: the handshake succeeded without --allow-env — the env var was read ungated'

	// 3b. …and the RIGHT pin passes. Without this row a pin check that
	//     refused everything would look identical to one that works, and
	//     the digest the dial computes would never be compared with a
	//     digest computed anywhere else. tlt_pin is openssl's SHA-256 of
	//     the certificate's DER SubjectPublicKeyInfo.
	goodpin := tlt_run('goodpin', '', grants, "[\$http:get '${url}' {tls: {ca: ${ca}, cert: ${crt}, key: ${k}, server-name: 'localhost', pin: '${tlt_pin}'}}]")
	assert goodpin == '200', 'pin-match: expected 200, got "${goodpin}"'

	// 6. the CONNECT tunnel: an https target reached through a proxy.
	tunneled := tlt_run('tunnel', '', grants + ' --allow-net=127.0.0.1:${proxy_port}',
		"[\$http:get '${url}' {proxy: 'http://127.0.0.1:${proxy_port}', tls: {ca: ${ca}, cert: ${crt}, key: ${k}, server-name: 'localhost'}}]")
	assert tunneled == '200', 'connect-tunnel: expected 200 through the proxy, got "${tunneled}"'

	os.rm(ca_file) or {}
}
