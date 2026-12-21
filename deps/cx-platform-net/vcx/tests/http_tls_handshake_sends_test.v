// http_tls_handshake_sends_test.v — cx-platform-net#29: a TLS handshake's
// records leave the server in one send(2) per flight.
//
// Counted on box-p (1,000-client handshake waves, ECDSA P-256, the server's
// libSystem calls split by function with an interposer, box-p-n29c): a cx
// connection that handshakes and answers one request made 9 send(2) calls and
// 11.5 read(2) calls, and 37 unix system calls in all at 16 reactors (30 at
// one) against Python's 14.6. mbedtls hands its bio one record per handshake
// message, and the reactor's bio sent each one on its own: ServerHello,
// EncryptedExtensions, Certificate, CertificateVerify and Finished were five
// sends of one flight, each a trip through the loopback for the client to
// wake on. OpenSSL under Python's asyncio writes a flight with one send.
//
// Here twenty connections each handshake (full, TLS 1.3) and answer one
// request the way a reactor drives them; the server may make at most three
// send(2) calls per connection: its flight, its session ticket, the response.
module main

import cxnet

#include "@DIR/tls_handshake_sends_probe.h"

fn C.ths_run(cert &char, key &char, n int, fails &i64) i64

const ths_conns = 20

fn test_a_handshake_flight_leaves_in_one_send() {
	_ = cxnet.send_guard_serial()
	pair := gen_tls_loopback_pair()
	mut fails := i64(0)
	sends := C.ths_run(&char(pair.cert_path.str), &char(pair.key_path.str), ths_conns, &fails)
	per := f64(sends) / f64(ths_conns)
	println('tls-handshake-sends: ${ths_conns} connections (full handshake + one request answered): ${sends} send(2) calls, ${per:.2f} per connection, ${fails} failed')
	assert sends >= 0, 'the probe could not load the generated certificate pair'
	assert fails == 0, '${fails} of ${ths_conns} connections did not complete'
	assert sends <= i64(3 * ths_conns), 'a connection made ${per:.2f} send(2) calls (at most 3: the flight, the ticket, the response)'
}
