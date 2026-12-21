// http_tls_record_locks_test.v — cx-platform-net#29: a TLS record a reactor
// writes never waits for the darwin send guard.
//
// Measured on box-p (1,000-client handshake waves, ECDSA P-256): the cx server
// spent 315 us of CPU per handshake at its default 16 TLS reactors against
// Python's 212 with 4 processes, and the whole gap was kernel time growing
// with the reactor count (41 us at 1 reactor, 72 at 4, 138 at 16; user time
// equal to Python's). The samples sat in os_unfair_lock's kernel wait under
// mbedtls_ssl_flush_output -> cx_tls_bio_send: every handshake record took
// the darwin send guard (cx_send_lock, cx_send_guard.h) and the sender queue's
// lock (cx_tx_lock, only to read whether this connection had queued records),
// and sixteen reactors writing at once queued and slept on both.
//
// Here sixteen threads each hold one connection the way a reactor holds it
// for a handshake step, and write 2,000 records of 1 KB through its send bio
// at once: every byte must arrive in order, and no reactor record may wait
// for the darwin send guard — a record finds it free and goes out, or joins
// its connection's queue for the sender thread (elsewhere the guard does not
// serialize and nothing waits).
module main

import cxnet

#include "@DIR/tls_record_lock_probe.h"

fn C.trl_run(threads int, records int, len int, slow &i64, fails &i64) i64

const trl_threads = 16
const trl_records = 2000
const trl_len = 1024

fn test_reactor_records_never_wait_for_the_send_guard() {
	_ = cxnet.send_guard_serial()
	mut slow := i64(0)
	mut fails := i64(0)
	got := C.trl_run(trl_threads, trl_records, trl_len, &slow, &fails)
	total := i64(trl_threads) * trl_records
	println('tls-record-locks: ${trl_threads} reactor threads x ${trl_records} records of ${trl_len} B: arrived ${got} of ${total * trl_len} B, send failures ${fails}, waited for the send guard ${slow} times, serial guard ${cxnet.send_guard_serial()}')
	assert fails == 0, 'a record write failed'
	assert got == total * trl_len, 'bytes lost: ${got} of ${total * trl_len}'
	assert slow == 0, 'reactor records waited for the send guard ${slow} times in ${total}'
}
