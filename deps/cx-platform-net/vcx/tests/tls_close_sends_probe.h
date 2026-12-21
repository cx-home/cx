// tls_close_sends_probe.h — http_tls_close_sends_test.v's C side
// (cx-platform-net#29): connections that handshake (full, TLS 1.3), answer one
// request and end the way a Connection: close response ends them — the FIN
// (cx_tx_shut_after, then shutdown(2) when nothing is queued), the client's
// close, the context freed — counting the server's send(2) calls.
#ifndef TLS_CLOSE_SENDS_PROBE_H
#define TLS_CLOSE_SENDS_PROBE_H
#include "tls_handshake_sends_probe.h"

static int tcs_one(cx_tls_server *s, mbedtls_ssl_config *cconf) {
	int sv[2];
	if (socketpair(AF_UNIX, SOCK_STREAM, 0, sv) != 0) {
		return 0;
	}
	fcntl(sv[0], F_SETFL, fcntl(sv[0], F_GETFL, 0) | O_NONBLOCK);
#ifdef SO_NOSIGPIPE
	int nosig = 1; // a send after the FIN fails with EPIPE, not a signal
	setsockopt(sv[0], SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof nosig);
#endif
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
	// the end of a Connection: close response (services_listener's closing path)
	if (cx_tx_shut_after(c)) {
		shutdown(sv[0], SHUT_WR);
	}
	pthread_join(th, NULL);
	close(sv[1]); // the client is gone: the reactor reads EOF and frees the context
	cx_tls_conn_free(c);
	close(sv[0]);
	return ok && a.ok;
}

static long tcs_run(const char *cert, const char *key, int n, long *fails) {
	(void) psa_crypto_init();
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
	for (int i = 0; i < n; i++) {
		if (!tcs_one(s, &cconf)) (*fails)++;
	}
	long sends = atomic_load(&cx_send_calls) - s0;
	mbedtls_ssl_config_free(&cconf);
	cx_tls_server_free(s);
	return sends;
}
#endif
