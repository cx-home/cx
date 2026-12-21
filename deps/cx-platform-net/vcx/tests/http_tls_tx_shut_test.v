// http_tls_tx_shut_test.v — cx-platform-net#29: an executor that ends a
// Connection: close response hands its FIN to the sender thread instead of
// waiting for the queued records.
//
// Counted on box-p after the drain stopped yielding (box-p-n29drc, 1,000-client
// handshake waves at 16 reactors, every request Connection: close): about
// one condition wait per handshake plus 0.55 broadcasts, and the server's
// kernel time per handshake 55.1 us against Python's 38.3 (box-p-rc11y). Each
// one is the executor's flush before its shutdown(2): the response it just
// wrote still sits in the darwin sender's queue, so it slept until the sender
// woke it.
//
// Here five connections each queue 256 KB of records for the sender on a
// socket pair whose reader starts 20 ms later, then end the response: the
// reader gets every byte and then the end of the stream, and the close gives
// up the CPU not once — the sender puts the FIN after the last record.
module main

import cxnet

#include "@DIR/tls_tx_shut_probe.h"

fn C.tsh_run(cert &char, key &char, n int, bytes int, delay_ms int, fails &i64) i64

const tsh_conns = 5

fn test_a_closing_response_hands_its_fin_to_the_sender() {
	_ = cxnet.send_guard_serial()
	pair := gen_tls_loopback_pair()
	mut fails := i64(0)
	waits := C.tsh_run(&char(pair.cert_path.str), &char(pair.key_path.str), tsh_conns,
		256 * 1024, 20, &fails)
	println('tls-tx-shut: ${tsh_conns} closing responses (256 KB queued, reader 20 ms late): ${waits} waits, ${fails} failed')
	assert waits >= 0, 'the probe could not load the generated certificate pair'
	assert fails == 0, '${fails} of ${tsh_conns} readers did not get every byte and then the end of the stream'
	assert waits == 0, 'the closes gave up the CPU ${waits} times (none: the sender puts the FIN after the last record)'
}
