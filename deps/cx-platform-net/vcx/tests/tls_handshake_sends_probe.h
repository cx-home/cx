// tls_handshake_sends_probe.h — the probe of http_tls_handshake_sends_test.v
// (cx-platform-net#29): `n` connections, one after another, each a full TLS
// handshake and one request answered over a socket pair. The server side is
// driven the way a reactor drives it (cx_tls_conn_handshake steps and
// cx_tls_conn_read on a nonblocking descriptor, poll between steps), the
// response written the way the reactor's write path writes it
// (cx_tls_conn_write_all); the client is an mbedtls client on its own thread.
// Answers the server's send(2) calls over the n connections (cx_send_calls,
// cx_send_guard.h); *fails = connections that did not complete; ths_reads()
// then answers the server's read(2) calls over them (cx_recv_calls).
#ifndef TLS_HANDSHAKE_SENDS_PROBE_H
#define TLS_HANDSHAKE_SENDS_PROBE_H
#include <poll.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <fcntl.h>
#include <unistd.h>
#include <sys/ioctl.h>
#include "../cxnet/cx_tls_reactor.h"
#include "psa/crypto.h"
typedef struct {
	int fd;
	mbedtls_ssl_config *conf;
	int ok;
} ths_client;
static int ths_send(void *ctx, const unsigned char *b, size_t n) {
	ssize_t r = send(*(int *) ctx, b, n, 0);
	return r < 0 ? MBEDTLS_ERR_NET_SEND_FAILED : (int) r;
}
static int ths_recv(void *ctx, unsigned char *b, size_t n) {
	ssize_t r = recv(*(int *) ctx, b, n, 0);
	return r < 0 ? MBEDTLS_ERR_NET_RECV_FAILED : (int) r;
}
static void *ths_client_run(void *p) {
	ths_client *a = (ths_client *) p;
	mbedtls_ssl_context ssl;
	mbedtls_ssl_init(&ssl);
	if (mbedtls_ssl_setup(&ssl, a->conf) == 0) {
		mbedtls_ssl_set_bio(&ssl, &a->fd, ths_send, ths_recv, NULL);
		int r = mbedtls_ssl_handshake(&ssl);
		if (r == 0 && mbedtls_ssl_write(&ssl, (const unsigned char *) "ping", 4) == 4) {
			unsigned char buf[16];
			for (int i = 0; i < 16; i++) {
				r = mbedtls_ssl_read(&ssl, buf, sizeof buf);
				if (r > 0) {
					a->ok = r == 4 && memcmp(buf, "pong", 4) == 0;
					break;
				}
				if (r != MBEDTLS_ERR_SSL_WANT_READ
#ifdef MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET
					&& r != MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET
#endif
				) {
					break;
				}
			}
		}
	}
	mbedtls_ssl_free(&ssl);
	return NULL;
}
static int ths_wait(int fd, short ev) {
	struct pollfd q = {fd, ev, 0};
	return poll(&q, 1, 5000);
}
// one connection; 1 when the client got its answer
static int ths_one(cx_tls_server *s, mbedtls_ssl_config *cconf) {
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
		return 0;
	}
	fcntl(sv[0], F_SETFL, fcntl(sv[0], F_GETFL, 0) | O_NONBLOCK);
	int err = 0;
	cx_tls_conn *c = cx_tls_conn_new(s, sv[0], &err);
	if (c == NULL) {
		close(sv[0]);
		close(sv[1]);
		return 0;
	}
	ths_client a = {sv[1], cconf, 0};
	pthread_t th;
	pthread_create(&th, NULL, ths_client_run, &a);
	int ok = 0;
	for (int i = 0; i < 1000; i++) {
		int r = cx_tls_conn_handshake(c);
		if (r == 0) {
			ok = 1;
			break;
		}
		if (r < 0) break;
		if (r == 1) ths_wait(sv[0], POLLIN);
		else if (r == 2) ths_wait(sv[0], POLLOUT);
	}
	if (ok) {
		ok = 0;
		unsigned char buf[64];
		for (int i = 0; i < 1000; i++) {
			int r = cx_tls_conn_read(c, buf, sizeof buf);
			if (r > 0) {
				ok = r == 4 && memcmp(buf, "ping", 4) == 0;
				break;
			}
			if (r != -1) break;
			ths_wait(sv[0], POLLIN);
		}
	}
	if (ok) {
		ok = cx_tls_conn_write_all(c, (const unsigned char *) "pong", 4, 5000);
	}
	(void) cx_tx_drain(c); // whatever went to the sender thread is on the wire (and counted)
	pthread_join(th, NULL);
	c->hs_done = 0; // no close_notify: only the handshake and the answer are counted
	cx_tls_conn_free(c);
	close(sv[0]);
	close(sv[1]);
	return ok && a.ok;
}
static long ths_reads_last;
static long ths_reads(void) {
	return ths_reads_last;
}
static long ths_run(const char *cert, const char *key, int n, long *fails) {
	(void) psa_crypto_init(); // TLS 1.3 under mbedtls 3 (idempotent)
	int err = 0;
	cx_tls_server *s = cx_tls_server_new(cert, key, "", NULL, &err);
	if (s == NULL) {
		*fails = n;
		return -1;
	}
	mbedtls_ssl_config cconf;
	mbedtls_ssl_config_init(&cconf);
	mbedtls_ssl_config_defaults(&cconf, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
	mbedtls_ssl_conf_authmode(&cconf, MBEDTLS_SSL_VERIFY_NONE);
	mbedtls_ssl_conf_rng(&cconf, cx_tls_rng, s);
	*fails = 0;
	long s0 = atomic_load(&cx_send_calls);
	long r0 = atomic_load(&cx_recv_calls);
	for (int i = 0; i < n; i++) {
		if (!ths_one(s, &cconf)) (*fails)++;
	}
	long sends = atomic_load(&cx_send_calls) - s0;
	ths_reads_last = atomic_load(&cx_recv_calls) - r0;
	mbedtls_ssl_config_free(&cconf);
	cx_tls_server_free(s);
	return sends;
}
// ths_pipe_run — `n` connections whose client, once handshaken, writes two
// requests as two records back to back ("ping", "pong") and reads nothing.
// The server handshakes, waits until both records are on its socket, reads
// once (the first), and then the second must still be announced: the socket
// is readable or the connection holds it (cx_tls_conn_pending) — a record the
// recv bio read ahead and no event will announce again is a pipelined request
// never answered. Answers the connections where the second was stranded or
// never read; -1 when the pair did not load.
static void *ths_pipe_client(void *p) {
	ths_client *a = (ths_client *) p;
	mbedtls_ssl_context ssl;
	mbedtls_ssl_init(&ssl);
	if (mbedtls_ssl_setup(&ssl, a->conf) == 0) {
		mbedtls_ssl_set_bio(&ssl, &a->fd, ths_send, ths_recv, NULL);
		if (mbedtls_ssl_handshake(&ssl) == 0
			&& mbedtls_ssl_write(&ssl, (const unsigned char *) "ping", 4) == 4
			&& mbedtls_ssl_write(&ssl, (const unsigned char *) "pong", 4) == 4) {
			a->ok = 1;
		}
		unsigned char b[64];
		(void) recv(a->fd, b, sizeof b, 0); // until the server closes
	}
	mbedtls_ssl_free(&ssl);
	return NULL;
}
static int ths_pipe_one(cx_tls_server *s, mbedtls_ssl_config *cconf) {
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
		return 0;
	}
	fcntl(sv[0], F_SETFL, fcntl(sv[0], F_GETFL, 0) | O_NONBLOCK);
	int err = 0;
	cx_tls_conn *c = cx_tls_conn_new(s, sv[0], &err);
	if (c == NULL) {
		close(sv[0]);
		close(sv[1]);
		return 0;
	}
	ths_client a = {sv[1], cconf, 0};
	pthread_t th;
	pthread_create(&th, NULL, ths_pipe_client, &a);
	int ok = 0;
	for (int i = 0; i < 1000; i++) {
		int r = cx_tls_conn_handshake(c);
		if (r == 0) {
			ok = 1;
			break;
		}
		if (r < 0) break;
		if (r == 1) ths_wait(sv[0], POLLIN);
		else if (r == 2) ths_wait(sv[0], POLLOUT);
	}
	unsigned char buf[64];
	if (ok) { // both records (5 + 4 + 1 + 16 bytes each, TLS 1.3 AES-GCM) on the socket or read ahead
		ok = 0;
		for (int i = 0; i < 1000; i++) {
			int q = 0;
			if (ioctl(sv[0], FIONREAD, &q) == 0 && q + cx_tls_conn_pending(c) >= 52) {
				ok = 1;
				break;
			}
			usleep(1000);
		}
	}
	if (ok) {
		ok = 0;
		for (int i = 0; i < 1000; i++) {
			int r = cx_tls_conn_read(c, buf, sizeof buf);
			if (r > 0) {
				ok = r == 4 && memcmp(buf, "ping", 4) == 0;
				break;
			}
			if (r != -1) break;
			ths_wait(sv[0], POLLIN);
		}
	}
	if (ok) {
		struct pollfd q = {sv[0], POLLIN, 0};
		ok = poll(&q, 1, 0) > 0 || cx_tls_conn_pending(c) > 0;
	}
	if (ok) {
		ok = 0;
		for (int i = 0; i < 1000; i++) {
			int r = cx_tls_conn_read(c, buf, sizeof buf);
			if (r > 0) {
				ok = r == 4 && memcmp(buf, "pong", 4) == 0;
				break;
			}
			if (r != -1) break;
			ths_wait(sv[0], POLLIN);
		}
	}
	c->hs_done = 0;
	cx_tls_conn_free(c);
	shutdown(sv[0], SHUT_RDWR);
	pthread_join(th, NULL);
	close(sv[0]);
	close(sv[1]);
	return ok && a.ok;
}
static long ths_pipe_run(const char *cert, const char *key, int n) {
	(void) psa_crypto_init();
	int err = 0;
	cx_tls_server *s = cx_tls_server_new(cert, key, "", NULL, &err);
	if (s == NULL) {
		return -1;
	}
	mbedtls_ssl_config cconf;
	mbedtls_ssl_config_init(&cconf);
	mbedtls_ssl_config_defaults(&cconf, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
	mbedtls_ssl_conf_authmode(&cconf, MBEDTLS_SSL_VERIFY_NONE);
	mbedtls_ssl_conf_rng(&cconf, cx_tls_rng, s);
	long bad = 0;
	for (int i = 0; i < n; i++) {
		if (!ths_pipe_one(s, &cconf)) bad++;
	}
	mbedtls_ssl_config_free(&cconf);
	cx_tls_server_free(s);
	return bad;
}
#endif
