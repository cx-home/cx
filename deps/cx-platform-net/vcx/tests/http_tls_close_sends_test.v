// http_tls_close_sends_test.v — cx-platform-net#29: a TLS connection that
// handshakes, answers one request and closes costs the server two send(2)
// calls: its flight, then the session ticket together with the response.
//
// Counted on box-p (16-reactor handshake wave, the server's libSystem calls
// split by function with an interposer, box-p-n29rsc on net main 3d1087b): 4.00
// send and 4.00 sendto per handshake, herd sys 55.1 us per handshake against
// Python's 38.3 (box-p-rc11y). The four: the flight; the session ticket, alone,
// at the end of the handshake step that read the client's Finished (the
// request came with that Finished, so the response follows at once); the
// response; and the close_notify written when the context is freed — after
// the FIN a Connection: close response puts on the socket, so that send(2)
// only fails with EPIPE.
//
// Here twenty connections each handshake (full, TLS 1.3), answer one request,
// end with the FIN the way services_listener's closing path does
// (cx_tx_shut_after, then shutdown(2)) and are freed after the client closes:
// at most two send(2) calls per connection, and every client got its answer.
module main

import cxnet

#include "@DIR/tls_close_sends_probe.h"

fn C.tcs_run(cert &char, key &char, n int, fails &i64) i64

const tcs_conns = 20

fn test_a_closed_connection_costs_two_sends() {
	_ = cxnet.send_guard_serial()
	pair := gen_tls_loopback_pair()
	mut fails := i64(0)
	sends := C.tcs_run(&char(pair.cert_path.str), &char(pair.key_path.str), tcs_conns, &fails)
	per := f64(sends) / f64(tcs_conns)
	println('tls-close-sends: ${tcs_conns} connections (full handshake, one request answered, FIN, freed): ${sends} send(2) calls, ${per:.2f} per connection, ${fails} failed')
	assert sends >= 0, 'the probe could not load the generated certificate pair'
	assert fails == 0, '${fails} of ${tcs_conns} connections did not complete'
	assert sends <= i64(2 * tcs_conns), 'a connection made ${per:.2f} send(2) calls (at most 2: the flight, then the ticket with the response; no close_notify after the FIN)'
}
