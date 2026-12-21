// http_tls_handshake_reads_test.v — cx-platform-net#29: a TLS handshake reads
// what the client sent in as few read(2) calls as it arrived in.
//
// Counted on box-p (1,000-client handshake waves, ECDSA P-256, the server's
// libSystem calls split by function with an interposer, box-p-n29c / n29c3): a
// cx connection that handshakes and answers one request made 11.2-11.5 read(2)
// calls at any reactor count, against Python's 14.6 unix calls in all; the
// server's kernel time per handshake stayed 1.2-2.2x Python's (box-p-rc11v:
// 82.9 us against 37.0). mbedtls asks its recv bio for one record header (5
// bytes) and then for the record's body, so every record the client sent —
// ClientHello, ChangeCipherSpec, Finished, the request — cost two reads, and
// each step one more that found nothing. OpenSSL under Python's asyncio reads
// what the socket holds at once.
//
// Here twenty connections each handshake (full, TLS 1.3) and answer one
// request the way a reactor drives them; the server may make at most five
// read(2) calls per connection on average: the ClientHello, the read that finds
// nothing after the server's flight, the client's Finished, the request — and
// one more for a record the client's socket sent on its own.
module main

import cxnet

#include "@DIR/tls_handshake_sends_probe.h"

fn C.ths_run(cert &char, key &char, n int, fails &i64) i64
fn C.ths_reads() i64
fn C.ths_pipe_run(cert &char, key &char, n int) i64

const thr_conns = 20

fn test_a_handshake_reads_a_flight_in_one_read() {
	_ = cxnet.send_guard_serial()
	pair := gen_tls_loopback_pair()
	mut fails := i64(0)
	sends := C.ths_run(&char(pair.cert_path.str), &char(pair.key_path.str), thr_conns, &fails)
	reads := C.ths_reads()
	per := f64(reads) / f64(thr_conns)
	println('tls-handshake-reads: ${thr_conns} connections (full handshake + one request answered): ${reads} read(2) calls, ${per:.2f} per connection, ${fails} failed')
	assert sends >= 0, 'the probe could not load the generated certificate pair'
	assert fails == 0, '${fails} of ${thr_conns} connections did not complete'
	assert reads <= i64(5 * thr_conns), 'a connection made ${per:.2f} read(2) calls (at most 5 on average: the ClientHello, the empty read after the flight, the Finished, the request, one more)'
}

// a request the client pipelined behind another, in its own record, is never
// left where no event announces it: after the first is read the second is
// still on the socket or held by the connection, and it reads
fn test_a_pipelined_record_behind_a_read_is_still_announced() {
	_ = cxnet.send_guard_serial()
	pair := gen_tls_loopback_pair()
	bad := C.ths_pipe_run(&char(pair.cert_path.str), &char(pair.key_path.str), thr_conns)
	println('tls-handshake-reads: ${thr_conns} connections with two pipelined records: ${bad} stranded or unread')
	assert bad == 0, '${bad} of ${thr_conns} connections left a pipelined record unannounced or unread (-1: the pair did not load)'
}
