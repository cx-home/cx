// tls_record_lock_probe.h — the probe of http_tls_record_locks_test.v
// (cx-platform-net#29): `threads` reactor threads each hold one TLS
// connection, as a reactor holds a connection while it steps its handshake,
// and write `records` records of `len` bytes through the connection's send bio
// (cx_tls_bio_send, cx_tls_reactor.h) on their own socket pair, all at once.
// A reader thread per pair drains the other end. Answers the bytes that
// arrived; *slow = the records the writers sent after waiting for the darwin
// send guard (cx_send_guard_waits_tl, cx_send_guard.h).
#ifndef TLS_RECORD_LOCK_PROBE_H
#define TLS_RECORD_LOCK_PROBE_H
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>
#include "../cxnet/cx_tls_reactor.h"

typedef struct {
	cx_tls_conn *c;
	int fd_read;
	int records, len;
	long slow, fails, got;
	atomic_int *go;
} trl_arg;

static void *trl_writer(void *p) {
	trl_arg *a = (trl_arg *) p;
	unsigned char *buf = (unsigned char *) malloc((size_t) a->len);
	memset(buf, 0x17, (size_t) a->len);
	cx_send_guard_waits_tl = 0;
	while (atomic_load(a->go) == 0) {
		sched_yield();
	}
	for (int i = 0; i < a->records; i++) {
		pthread_mutex_lock(&a->c->mu);
		a->c->reactor_now = 1;
		int off = 0;
		while (off < a->len) {
			int r = cx_tls_bio_send(&a->c->net, buf + off, (size_t) (a->len - off));
			if (r > 0) {
				off += r;
			} else if (r == MBEDTLS_ERR_SSL_WANT_WRITE) {
				struct pollfd q = {a->c->net.fd, POLLOUT, 0};
				(void) poll(&q, 1, 10);
			} else {
				a->fails++;
				break;
			}
		}
		a->c->reactor_now = 0;
		pthread_mutex_unlock(&a->c->mu);
	}
	a->slow = cx_send_guard_waits_tl;
	free(buf);
	return NULL;
}

static void *trl_reader(void *p) {
	trl_arg *a = (trl_arg *) p;
	long want = (long) a->records * a->len;
	unsigned char buf[65536];
	while (a->got < want) {
		ssize_t n = read(a->fd_read, buf, sizeof buf);
		if (n <= 0) {
			break;
		}
		a->got += n;
	}
	return NULL;
}

static long trl_run(int threads, int records, int len, long *slow, long *fails) {
	trl_arg *as = (trl_arg *) calloc((size_t) threads, sizeof(trl_arg));
	pthread_t *wt = (pthread_t *) calloc((size_t) threads, sizeof(pthread_t));
	pthread_t *rt = (pthread_t *) calloc((size_t) threads, sizeof(pthread_t));
	atomic_int go = 0;
	for (int i = 0; i < threads; i++) {
		int sv[2];
		if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
			return -1;
		}
		fcntl(sv[0], F_SETFL, fcntl(sv[0], F_GETFL, 0) | O_NONBLOCK);
		cx_tls_conn *c = (cx_tls_conn *) calloc(1, sizeof(cx_tls_conn));
		pthread_mutex_init(&c->mu, NULL);
		c->net.fd = sv[0];
		as[i].c = c;
		as[i].fd_read = sv[1];
		as[i].records = records;
		as[i].len = len;
		as[i].go = &go;
		pthread_create(&rt[i], NULL, trl_reader, &as[i]);
	}
	for (int i = 0; i < threads; i++) {
		pthread_create(&wt[i], NULL, trl_writer, &as[i]);
	}
	atomic_store(&go, 1);
	long got = 0;
	*slow = 0;
	*fails = 0;
	for (int i = 0; i < threads; i++) {
		pthread_join(wt[i], NULL);
		(void) cx_tx_drain(as[i].c); // records queued for the sender thread reach the wire
		pthread_join(rt[i], NULL);
		got += as[i].got;
		*slow += as[i].slow;
		*fails += as[i].fails;
		close(as[i].c->net.fd);
		close(as[i].fd_read);
		pthread_mutex_destroy(&as[i].c->mu);
		free(as[i].c);
	}
	free(as);
	free(wt);
	free(rt);
	return got;
}
#endif
