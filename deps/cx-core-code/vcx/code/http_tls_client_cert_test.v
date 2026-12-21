module code

import cx
import net.mbedtls
import time

// http_tls_client_cert_test.v — https://github.com/cx-home/v/issues/81: an
// https request with no client certificate, sent to a listener that requires
// one, is refused as a TLS failure, CXER4512 (net.md §9: client-cert is a
// handshake failure), never as E_HTTP_INVALID_RESPONSE (CXER4526).
//
// Since cx-home/v#78 the client answers a CertificateRequest with an empty
// Certificate, as TLS requires. Under TLS 1.3 the client's side of the
// handshake then COMPLETES (its Finished follows its Certificate), and the
// server's refusal only reaches it on the first read: mbedtls' read fails
// with an SSL-layer code (on darwin arm64, -0x7180, the server's alert in
// keys the client has already left). The exchange used to swallow that read
// error, parse the empty buffer and answer CXER4526. Before v#78 the client
// failed its own handshake (-0x6E00), so the same call read CXER4512 for a
// different reason.
//
// The certificate is cx-platform-net's http_client_tls_transport_test.v
// fixture: issued to `localhost`, self-signed, used as server identity and
// as the trust anchor.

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

fn mtls_listener() (&mbedtls.SSLListener, int) {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:0', mbedtls.SSLConnectConfig{
		cert:                   tlt_cert
		cert_key:               tlt_key
		validate:               true // require a client certificate
		verify:                 tlt_cert
		in_memory_verification: true
	}) or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr: ${err}') }).port() or { panic('port: ${err}') }
	spawn mtls_serve(mut l)
	return l, int(port)
}

fn mtls_serve(mut l mbedtls.SSLListener) {
	for {
		mut conn := l.accept() or {
			// a refused handshake (the case under test), or the listener
			// shut down at the test's end
			time.sleep(5 * time.millisecond)
			continue
		}
		mut buf := []u8{len: 4096}
		conn.read(mut buf) or {
			conn.shutdown() or {}
			continue
		}
		conn.write_string('HTTP/1.1 200 OK\r\nContent-Length: 4\r\nConnection: close\r\n\r\nmtls') or {}
		conn.shutdown() or {}
	}
}

fn mtls_get(port int, cert string, key string) cx.Node {
	return http_do_single('GET', 'https://127.0.0.1:${port}/', [][]string{}, []u8{},
		HttpReqOpts{
		tls:        NetTlsClientOpts{
			ca:          tlt_cert
			cert:        cert
			key:         key
			server_name: 'localhost'
		}
		timeout_ms: 10_000
	})
}

fn test_a_missing_client_certificate_is_a_tls_failure() {
	mut l, port := mtls_listener()
	caps_apply_spec('net=127.0.0.1:${port}') or { assert false, err.msg() }
	defer {
		caps_set_empty()
		l.shutdown() or {}
	}
	time.sleep(50 * time.millisecond)
	// the control: with the certificate the request is answered
	ok := mtls_get(port, tlt_cert, tlt_key)
	assert http_response_status(ok) == 200, 'mtls-ok: ${err_value_summary(ok)}'
	// without it the listener refuses: CXER4512, whichever side of the
	// handshake's end the refusal arrives on
	r := mtls_get(port, '', '')
	assert is_err_value(r), 'mtls-no-cert answered a response'
	assert err_value_summary(r).contains('CXER4512'), 'mtls-no-cert: expected CXER4512, got ${err_value_summary(r)}'
}
