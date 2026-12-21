// http_tls_tx_drain_test.v — cx-platform-net#29: closing a TLS connection
// waits for its queued records without spinning on the scheduler.
//
// Counted on box-p (1,000-client handshake waves, ECDSA P-256, the server's
// libSystem calls split by function with an interposer, box-p-n29c /
// n29rdc): 7.7-12.4 sched_yield calls per handshake at 16 reactors, every one
// of them cx_tx_drain's — a close first waits until the darwin sender thread
// has put the connection's queued records on the wire, and that wait yielded
// up to 64 times and then slept 50 us at a time, each a system call, while
// the server's kernel time per handshake stood at 82.9 us against Python's
// 37.0 (box-p-rc11v).
//
// Here five connections each queue 256 KB of records for the sender on a
// socket pair whose reader starts 20 ms later, then drain: every byte
// arrives, and a drain gives up the CPU at most four times on average — it
// waits to be woken when the sender is done with its connection.
module main

import cxnet

#include "@DIR/tls_tx_drain_probe.h"

fn C.tdr_run(cert &char, key &char, n int, bytes int, delay_ms int, fails &i64) i64

const tdr_conns = 5

fn test_a_drain_waits_for_the_sender_without_spinning() {
	_ = cxnet.send_guard_serial()
	pair := gen_tls_loopback_pair()
	mut fails := i64(0)
	waits := C.tdr_run(&char(pair.cert_path.str), &char(pair.key_path.str), tdr_conns,
		256 * 1024, 20, &fails)
	per := f64(waits) / f64(tdr_conns)
	println('tls-tx-drain: ${tdr_conns} drains (256 KB queued, reader 20 ms late): ${waits} waits, ${per:.2f} per drain, ${fails} failed')
	assert waits >= 0, 'the probe could not load the generated certificate pair'
	assert fails == 0, '${fails} of ${tdr_conns} drains did not put every byte on the wire'
	assert waits <= i64(4 * tdr_conns), 'a drain gave up the CPU ${per:.2f} times (at most 4 on average: it sleeps until the sender wakes it)'
}
