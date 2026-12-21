// tls_tx_drain_probe.h — the probe of http_tls_tx_drain_test.v
// (cx-platform-net#29): `n` connections, one after another, each queue
// `bytes` bytes of records for the sender thread (cx_tx_enqueue, the TLS
// send bio's async path) on a socket pair whose reader starts `delay_ms`
// later, and then drain (cx_tx_drain, what every close of a TLS connection
// runs first). Answers the times the drains gave up the CPU over the n
// connections (cx_tx_drain_waits); *fails = connections whose drain did not
// report everything sent or whose reader did not get every byte.
#ifndef TLS_TX_DRAIN_PROBE_H
#define TLS_TX_DRAIN_PROBE_H
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>
#include "../cxnet/cx_tls_reactor.h"
#include "psa/crypto.h"
typedef struct {
	int fd;
	long want, got;
	int delay_ms;
} tdr_reader;
static void *tdr_read(void *p) {
	tdr_reader *a = (tdr_reader *) p;
	usleep((useconds_t) a->delay_ms * 1000);
	unsigned char buf[65536];
	while (a->got < a->want) {
		ssize_t r = read(a->fd, buf, sizeof buf);
		if (r <= 0) break;
		a->got += r;
	}
	return NULL;
}
static long tdr_run(const char *cert, const char *key, int n, int bytes, int delay_ms, long *fails) {
	(void) psa_crypto_init();
	int err = 0;
	cx_tls_server *s = cx_tls_server_new(cert, key, "", NULL, &err);
	if (s == NULL) {
		*fails = n;
		return -1;
	}
	unsigned char *buf = (unsigned char *) malloc((size_t) bytes);
	memset(buf, 0x17, (size_t) bytes);
	*fails = 0;
	long waits = 0;
	for (int i = 0; i < n; i++) {
		int sv[2];
		if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
			(*fails)++;
			continue;
		}
		fcntl(sv[0], F_SETFL, fcntl(sv[0], F_GETFL, 0) | O_NONBLOCK);
		cx_tls_conn *c = cx_tls_conn_new(s, sv[0], &err);
		if (c == NULL) {
			(*fails)++;
			close(sv[0]);
			close(sv[1]);
			continue;
		}
		tdr_reader a = {sv[1], bytes, 0, delay_ms};
		pthread_t th;
		pthread_create(&th, NULL, tdr_read, &a);
		pthread_mutex_lock(&c->mu);
		int r = cx_tx_enqueue(c, buf, (size_t) bytes);
		pthread_mutex_unlock(&c->mu);
		long w0 = atomic_load(&cx_tx_drain_waits);
		int all = cx_tx_drain(c);
		waits += atomic_load(&cx_tx_drain_waits) - w0;
		pthread_join(th, NULL);
		if (r != bytes || !all || a.got != bytes) (*fails)++;
		c->hs_done = 0;
		cx_tls_conn_free(c);
		close(sv[0]);
		close(sv[1]);
	}
	free(buf);
	cx_tls_server_free(s);
	return waits;
}
#endif
