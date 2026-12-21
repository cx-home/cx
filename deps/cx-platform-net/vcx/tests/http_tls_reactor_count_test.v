// http_tls_reactor_count_test.v — cx-platform-net#20: a TLS listener's
// default reactor count follows the cores, up to 16. The TLS reactors run the
// handshakes, and a server handshake is one private-key operation: about 12 ms
// for RSA-4096 under mbedtls. With the cleartext default of min(4, cores), a
// burst of 1,000 clients connecting at once queued behind 4 handshaking
// reactors (330 handshakes a second). The listen queue overflowed and the
// clients saw `connect ETIMEDOUT`, p99 ~1 s and 8.6k req/s, against
// stdlib asyncio+ssl's 24-71k. Cleartext keeps min(4, cores), because its
// reactors only parse.
module main

import cxnet

fn test_cleartext_default_stays_min_4_cores() {
	assert cxnet.http_default_reactors(28, false) == 4
	assert cxnet.http_default_reactors(4, false) == 4
	assert cxnet.http_default_reactors(2, false) == 2
	assert cxnet.http_default_reactors(0, false) == 1
}

fn test_tls_default_follows_the_cores_up_to_16() {
	assert cxnet.http_default_reactors(28, true) == 16
	assert cxnet.http_default_reactors(16, true) == 16
	assert cxnet.http_default_reactors(8, true) == 8
	assert cxnet.http_default_reactors(2, true) == 2
	assert cxnet.http_default_reactors(0, true) == 1
}
