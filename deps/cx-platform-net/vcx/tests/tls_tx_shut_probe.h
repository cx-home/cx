// tls_tx_shut_probe.h — the probe of http_tls_tx_shut_test.v
// (cx-platform-net#29): `n` connections, one after another, each queue
// `bytes` bytes of records for the sender thread (cx_tx_enqueue, the TLS
// send bio's async path) on a socket pair whose reader starts `delay_ms`
// later, and then end the response the way an executor ends a
// Connection: close answer — its FIN after the last record. With
// CX_TX_SHUT_AFTER the executor hands the FIN to the sender
// (cx_tx_shut_after) and goes on; without it the executor drains
// (cx_tx_drain) and shuts the descriptor down itself. Answers the times the
// closes gave up the CPU over the n connections (cx_tx_drain_waits);
// *fails = connections whose reader did not get every byte followed by the
// end of the stream.
#ifndef TLS_TX_SHUT_PROBE_H
#define TLS_TX_SHUT_PROBE_H
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <errno.h>
#include <poll.h>
#include <unistd.h>
#include "../cxnet/cx_tls_reactor.h"
#include "psa/crypto.h"
typedef struct {
	int fd;
	long want, got;
	int delay_ms, eof;
} tsh_reader;
// The reader waits in poll(2), 100 ms at a time, never in a blocking read:
// on darwin a shutdown(2) of the other end of an AF_UNIX pair can set the
// end of the stream without waking a reader already asleep in read(2)
// (box-2 11-24, test-net-real at 28 jobs: the reader had every byte, a
// MSG_PEEK read answered 0 = end of stream, a second shutdown answered
// ENOTCONN = already shut, and read(2) slept on for 12 min). A fresh poll
// sees that end. 10 s with nothing new ends the read: the FIN never came,
// and the connection counts as a failure instead of hanging the test.
static void *tsh_read(void *p) {
	tsh_reader *a = (tsh_reader *) p;
	usleep((useconds_t) a->delay_ms * 1000);
	unsigned char buf[65536];
	int quiet = 0;
	for (;;) {
		struct pollfd pf = {a->fd, POLLIN, 0};
		int pr = poll(&pf, 1, 100);
		if (pr == 0) {
			if (++quiet >= 100) break;
			continue;
		}
		if (pr < 0) {
			if (errno == EINTR) continue;
			break;
		}
		quiet = 0;
		ssize_t r = read(a->fd, buf, sizeof buf);
		if (r == 0) {
			a->eof = 1;
			break;
		}
		if (r < 0) break;
		a->got += r;
	}
	return NULL;
}
// tsh_end — the close of a Connection: close response
static void tsh_end(cx_tls_conn *c, int fd) {
#ifdef CX_TX_SHUT_AFTER
	if (cx_tx_shut_after(c)) shutdown(fd, SHUT_WR);
#else
	(void) cx_tx_drain(c);
	shutdown(fd, SHUT_WR);
#endif
}
static long tsh_run(const char *cert, const char *key, int n, int bytes, int delay_ms, long *fails) {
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
		tsh_reader a = {sv[1], bytes, 0, delay_ms, 0};
		pthread_t th;
		pthread_create(&th, NULL, tsh_read, &a);
		pthread_mutex_lock(&c->mu);
		int r = cx_tx_enqueue(c, buf, (size_t) bytes);
		pthread_mutex_unlock(&c->mu);
		long w0 = atomic_load(&cx_tx_drain_waits);
		tsh_end(c, sv[0]);
		waits += atomic_load(&cx_tx_drain_waits) - w0;
		pthread_join(th, NULL);
		if (r != bytes || a.got != bytes || !a.eof) (*fails)++;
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
