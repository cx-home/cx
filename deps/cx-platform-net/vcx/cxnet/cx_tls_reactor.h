#ifndef CX_TLS_REACTOR_H
#define CX_TLS_REACTOR_H
// cx_tls_reactor.h — TLS driven from the picoev reactors (cx-platform-net#17,
// cx-platform-xap#20's 10k-connection row; behind CX_TLS_REACTOR).
//
// One cx_tls_server per listener: the ssl config, the certificate and key, and
// a locked RNG, shared read-only by every connection. One cx_tls_conn per
// accepted descriptor: an ssl context over the reactor's NONBLOCKING socket
// (cx_tls_bio_send / mbedtls_net_recv, no select — any descriptor number works). The
// reactor thread drives the handshake and the reads; executors and SSE
// publishers write. mbedtls permits one operation on a context at a time, so
// every operation holds the connection's mutex — the reactor only TRIES it
// (a write in progress defers the read to the next event, never parks the
// reactor behind a slow client's drain).
#include <pthread.h>
#include <stdio.h>
#include <poll.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <stdatomic.h>
#include <stddef.h>
#include <sched.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>
#include "mbedtls/ssl.h"
#include "mbedtls/net_sockets.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/x509_crt.h"
#include "mbedtls/pk.h"
#include "mbedtls/ssl_ticket.h"
#include "cx_send_guard.h"

typedef struct cx_tls_server {
	mbedtls_ssl_config conf;
	mbedtls_x509_crt crt;
	mbedtls_pk_context key;
	mbedtls_ctr_drbg_context drbg;
	mbedtls_entropy_context entropy;
	pthread_mutex_t rng_mu;
	char *alpn_store;
	const char *alpn[4];
	// session tickets (cx-platform-net#21): a client that reconnects with one
	// resumes without a private-key operation. The ticket keys live only in
	// this process's memory and rotate every lifetime; a ticket never
	// outlives the process. ONE ticket context per LISTENER: every reactor's
	// server context of a listener seals and opens tickets with the first
	// one's keys (`tickets` = 1 there, 0 in the others), because a reconnect
	// is accepted by whichever reactor the kernel hands it to — per-reactor
	// keys resumed only when the reconnect landed on the issuing reactor
	// (1 in n). mbedtls_ssl_ticket_context carries its own mutex
	// (MBEDTLS_THREADING_C), so the reactors share it safely.
	mbedtls_ssl_ticket_context ticket;
	int tickets;
} cx_tls_server;

// process-wide handshake counters: completed handshakes, and the ones that
// resumed a session from a ticket (no private-key operation)
static atomic_ulong cx_tls_handshakes;
static atomic_ulong cx_tls_resumed;

// the ticket lifetime: a ticket is accepted for at most this long, and the
// ticket keys rotate on this period
#define CX_TLS_TICKET_LIFETIME_S 7200

// cx_tls_ticket_parse — mbedtls_ssl_ticket_parse, counting the tickets that
// resume a session
static int cx_tls_ticket_parse(void *p_ticket, mbedtls_ssl_session *session, unsigned char *buf, size_t len) {
	int r = mbedtls_ssl_ticket_parse(p_ticket, session, buf, len);
	if (r == 0) {
		atomic_fetch_add(&cx_tls_resumed, 1);
	}
	return r;
}

// CX_TLS_STATS=N: a `cx-tls: handshakes= resumed=` line on stderr every N
// completed handshakes (a diagnostic for the resumption rows; unset: none)
static long cx_tls_stats_every = -1;

static void cx_tls_stats_note(unsigned long n) {
	if (cx_tls_stats_every < 0) {
		const char *e = getenv("CX_TLS_STATS");
		cx_tls_stats_every = e != NULL ? atol(e) : 0;
	}
	if (cx_tls_stats_every > 0 && n % (unsigned long) cx_tls_stats_every == 0) {
		fprintf(stderr, "cx-tls: handshakes=%lu resumed=%lu\n", n, (unsigned long) atomic_load(&cx_tls_resumed));
	}
}

static unsigned long cx_tls_handshake_count(void) {
	return atomic_load(&cx_tls_handshakes);
}

static unsigned long cx_tls_resumed_count(void) {
	return atomic_load(&cx_tls_resumed);
}

// cx_tx — one encrypted chunk waiting for the darwin sender thread (below)
typedef struct cx_tx {
	struct cx_tx *next;
	size_t len, off;
	unsigned char data[];
} cx_tx;

typedef struct cx_tls_conn {
	mbedtls_ssl_context ssl;
	mbedtls_net_context net;
	pthread_mutex_t mu;
	int hs_done;
	// cx-platform-net#21, the darwin sender thread: the encrypted records an
	// executor wrote, in order, until the sender puts them on the wire. All of
	// these are under cx_tx_lock except async_now (the writer's, under mu).
	int async_now;
	// cx-platform-net#29: set (under mu) while the REACTOR runs an operation on
	// the context — a handshake step or a read — whose records it writes.
	int reactor_now;
	cx_tx *q_head, *q_tail;
	size_t q_bytes;
	int queued, in_sender, blocked, dead;
	// cx-platform-net#29: the response ending the connection asked for its FIN
	// after the last queued record (cx_tx_shut_after): the sender shuts the
	// descriptor down for writing when the queue empties
	int shut_wr;
	// the fields above as the writers and the drain read them WITHOUT
	// cx_tx_lock (cx-platform-net#29): CX_TX_PEND (records queued, not dead),
	// CX_TX_BUSY (queued records, or on the sender's list, in its hands or
	// parked) and CX_TX_DEAD; stored at the end of every cx_tx_lock section
	// that changes them (cx_tx_pub), so a reader never sees a half-made change
	_Atomic int tx_st;
	// set while a drain sleeps on this connection (cx_tx_drain): the section
	// that clears CX_TX_BUSY wakes it (cx-platform-net#29)
	_Atomic int drain_wait;
	struct cx_tls_conn *lnext; // the ready or the blocked list
	// cx-platform-net#29, one send per flight: while the reactor steps the
	// handshake or reads (cork_on, under mu) the records mbedtls writes are
	// gathered here and leave in one send at the end of the step
	// (cx_tls_cork_flush), not one send per handshake message
	int cork_on;
	size_t cork_len;
	unsigned char *cork;
	// cx-platform-net#29, the ticket rides with the response: the TLS 1.3
	// session ticket the handshake's last step writes stays here (the first
	// held_len bytes of cork) and leaves in one send with the next record —
	// the response, or a close_notify — not in a send of its own
	size_t held_len;
	// cx-platform-net#29: the descriptor was shut down for writing (the FIN of
	// a Connection: close response): no close_notify after it — that send(2)
	// could only fail with EPIPE
	_Atomic int fin;
	// cx-platform-net#29, reads: the recv bio reads what the socket holds (up
	// to CX_TLS_RB_CAP) and hands mbedtls each record header and body from
	// here (cx_tls_bio_recv); what is left — the request that came with the
	// Finished, a record pipelined behind the one read — goes out first to
	// the reads after it: cx_tls_fd_pending counts it (under mu), and the
	// reactor asks cx_tls_fd_buffered after it answered a request
	unsigned char *rb;
	size_t rb_off, rb_len;
	// set when a read ahead came back short — the socket held no more — and
	// cleared when the reactor next steps or reads (the event that announced
	// more): until then the bio answers WANT_READ without a read(2) that would
	// find nothing (cx-platform-net#29; level-triggered readiness still
	// announces whatever arrives meanwhile)
	int rb_dry;
} cx_tls_conn;

#define CX_TLS_RB_CAP 4096

#define CX_TLS_CORK_CAP 16384

#define CX_TX_PEND 1
#define CX_TX_BUSY 2
#define CX_TX_DEAD 4

// cx_tls_bio_send — the connection's mbedtls send bio: mbedtls_net_send's
// contract (WANT_WRITE on EAGAIN or EINTR, CONN_RESET on EPIPE or ECONNRESET)
// through cx_send_guarded (cx_send_guard.h, cx-platform-xap#20).
static int cx_tx_enqueue(cx_tls_conn *c, const unsigned char *buf, size_t len);
static int cx_tx_pending(cx_tls_conn *c);
static int cx_tx_on(void);
static int cx_tls_bio_send_now(cx_tls_conn *tc, const unsigned char *buf, size_t len);
static int cx_tls_cork_flush(cx_tls_conn *tc);
static int cx_tls_bio_send(void *ctx, const unsigned char *buf, size_t len) {
	cx_tls_conn *tc = (cx_tls_conn *) ((char *) ctx - offsetof(cx_tls_conn, net));
	if (!tc->cork_on && tc->held_len > 0) {
		// the held session ticket and this record leave together, in order
		tc->held_len = 0;
		if (tc->cork_len + len <= CX_TLS_CORK_CAP) {
			memcpy(tc->cork + tc->cork_len, buf, len);
			tc->cork_len += len;
			int f = cx_tls_cork_flush(tc);
			return f < 0 ? f : (int) len;
		}
		int f = cx_tls_cork_flush(tc);
		if (f < 0) {
			return f;
		}
	}
	if (tc->cork_on) {
		// cx-platform-net#29: gather the step's records (a flight is one record
		// per handshake message: ServerHello, EncryptedExtensions, Certificate,
		// CertificateVerify, Finished) and send them together at its end
		if (tc->cork_len + len > CX_TLS_CORK_CAP) {
			int f = cx_tls_cork_flush(tc);
			if (f < 0) {
				return f;
			}
		}
		if (len <= CX_TLS_CORK_CAP) {
			if (tc->cork == NULL) {
				tc->cork = (unsigned char *) malloc(CX_TLS_CORK_CAP);
			}
			if (tc->cork != NULL) {
				memcpy(tc->cork + tc->cork_len, buf, len);
				tc->cork_len += len;
				return (int) len;
			}
		}
	}
	return cx_tls_bio_send_now(tc, buf, len);
}

// cx_recv_calls — read(2) calls the TLS serve path made through its recv bio
// (cx-platform-net#29: box-p's interposer split, box-p-n29c, read 11.5 reads per
// connection that handshakes and answers one request; the tests read it).
static atomic_long cx_recv_calls;

// cx_tls_bio_recv — the connection's mbedtls recv bio: mbedtls_net_recv's
// contract, counted. While the handshake runs it reads what the socket holds
// at once and serves mbedtls's header and body reads from that (mbedtls asks
// for a record's 5-byte header, then its body: two reads per record the client
// sent; cx-platform-net#29, box-p-n29c3: 11.2-11.5 reads per connection).
static int cx_tls_bio_recv(void *ctx, unsigned char *buf, size_t len) {
	cx_tls_conn *tc = (cx_tls_conn *) ((char *) ctx - offsetof(cx_tls_conn, net));
	if (tc->rb_off == tc->rb_len && len < CX_TLS_RB_CAP) {
		if (tc->rb_dry) {
			return MBEDTLS_ERR_SSL_WANT_READ;
		}
		if (tc->rb == NULL) {
			tc->rb = (unsigned char *) malloc(CX_TLS_RB_CAP);
		}
		if (tc->rb != NULL) {
			atomic_fetch_add_explicit(&cx_recv_calls, 1, memory_order_relaxed);
			ssize_t r = read(tc->net.fd, tc->rb, CX_TLS_RB_CAP);
			if (r < 0) {
				if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
					return MBEDTLS_ERR_SSL_WANT_READ;
				}
				if (errno == EPIPE || errno == ECONNRESET) {
					return MBEDTLS_ERR_NET_CONN_RESET;
				}
				return MBEDTLS_ERR_NET_RECV_FAILED;
			}
			if (r == 0) {
				return 0;
			}
			tc->rb_off = 0;
			tc->rb_len = (size_t) r;
			tc->rb_dry = r < CX_TLS_RB_CAP;
		}
	}
	if (tc->rb_off < tc->rb_len) {
		size_t n = tc->rb_len - tc->rb_off;
		if (n > len) {
			n = len;
		}
		memcpy(buf, tc->rb + tc->rb_off, n);
		tc->rb_off += n;
		if (tc->rb_off == tc->rb_len) {
			tc->rb_off = tc->rb_len = 0;
			if (tc->hs_done) { // nothing read ahead: no buffer held while the connection idles
				free(tc->rb);
				tc->rb = NULL;
			}
		}
		return (int) n;
	}
	atomic_fetch_add_explicit(&cx_recv_calls, 1, memory_order_relaxed);
	return mbedtls_net_recv(ctx, buf, len);
}

// cx_tls_bio_send_now — one record (or a gathered flight) toward the wire:
// sent, or queued for the darwin sender thread behind what it already holds.
static int cx_tls_bio_send_now(cx_tls_conn *tc, const unsigned char *buf, size_t len) {
	void *ctx = &tc->net;
	// a record written while earlier ones still wait for the sender (a
	// session ticket, a close_notify, an alert) queues behind them: the TLS
	// record stream must reach the wire in sequence-number order
	if (tc->async_now || cx_tx_pending(tc)) {
		return cx_tx_enqueue(tc, buf, len);
	}
	long r;
	if (tc->reactor_now && cx_tx_on()) {
		// cx-platform-net#29: a reactor's record (a handshake flight, an alert,
		// a ticket) never sleeps on the darwin send guard. Sixteen reactors
		// handshaking a wave took it for every record and slept in the kernel
		// for it (138 us of kernel time per handshake at 16 reactors against 41
		// at one). Free guard: the record goes out here. Held guard: it joins
		// this connection's queue for the sender thread — the path an
		// executor's response takes, so sends stay one at a time (xap#20) and
		// the connection's records stay in order.
		r = cx_send_try_guarded(((mbedtls_net_context *) ctx)->fd, buf, len);
		if (r == -2) {
			return cx_tx_enqueue(tc, buf, len);
		}
	} else {
		r = cx_send_guarded(((mbedtls_net_context *) ctx)->fd, buf, len);
	}
	if (r >= 0) {
		return (int) r;
	}
	if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
		return MBEDTLS_ERR_SSL_WANT_WRITE;
	}
	if (errno == EPIPE || errno == ECONNRESET) {
		return MBEDTLS_ERR_NET_CONN_RESET;
	}
	return MBEDTLS_ERR_NET_SEND_FAILED;
}

// cx_tls_cork_flush — the gathered records, in one send when the socket takes
// them; what it does not take is queued for the sender thread (mbedtls was
// told they were written, so they must reach the wire, in order). 0, or the
// mbedtls error of a failed send.
static int cx_tls_cork_flush(cx_tls_conn *tc) {
	size_t n = tc->cork_len, off = 0;
	tc->cork_len = 0;
	while (off < n) {
		int r = cx_tls_bio_send_now(tc, tc->cork + off, n - off);
		if (r > 0) {
			off += (size_t) r;
			continue;
		}
		if (r == MBEDTLS_ERR_SSL_WANT_WRITE) {
			r = cx_tx_enqueue(tc, tc->cork + off, n - off);
			if (r > 0) {
				off = n;
				continue;
			}
		}
		return r < 0 ? r : MBEDTLS_ERR_NET_SEND_FAILED;
	}
	return 0;
}

// cx_tls_cork / cx_tls_uncork — around a reactor operation on the context
// (under mu): gather its records, then send them; uncork answers the flush's
// error (0 when everything is on the wire or queued for the sender)
static void cx_tls_cork(cx_tls_conn *tc) {
	tc->cork_on = 1;
	tc->cork_len = tc->held_len; // a held ticket goes first
}

static int cx_tls_uncork(cx_tls_conn *tc) {
	tc->cork_on = 0;
	if (tc->held_len > 0 && tc->cork_len == tc->held_len) {
		return 0; // nothing after the held ticket: it stays held
	}
	tc->held_len = 0;
	return tc->cork_len > 0 ? cx_tls_cork_flush(tc) : 0;
}

static int cx_tls_rng(void *p, unsigned char *out, size_t len) {
	cx_tls_server *s = (cx_tls_server *) p;
	pthread_mutex_lock(&s->rng_mu);
	int r = mbedtls_ctr_drbg_random(&s->drbg, out, len);
	pthread_mutex_unlock(&s->rng_mu);
	return r;
}

static void cx_tls_server_free(cx_tls_server *s) {
	if (s == NULL) {
		return;
	}
	mbedtls_ssl_config_free(&s->conf);
	if (s->tickets) {
		mbedtls_ssl_ticket_free(&s->ticket);
	}
	mbedtls_x509_crt_free(&s->crt);
	mbedtls_pk_free(&s->key);
	mbedtls_ctr_drbg_free(&s->drbg);
	mbedtls_entropy_free(&s->entropy);
	pthread_mutex_destroy(&s->rng_mu);
	free(s->alpn_store);
	free(s);
}

// cx_tls_server_new — `alpn` is a comma-separated protocol list ("" = none).
// `tickets_from`: NULL makes this context the listener's ticket owner (fresh
// keys); another context of the SAME listener makes this one seal and open
// tickets with that context's keys (it must outlive this one — listener
// contexts live for the process). NULL on failure with the mbedtls code (or
// -1) in *err.
static cx_tls_server *cx_tls_server_new(const char *cert_path, const char *key_path, const char *alpn, cx_tls_server *tickets_from, int *err) {
	cx_tls_server *s = (cx_tls_server *) calloc(1, sizeof(cx_tls_server));
	if (s == NULL) {
		*err = -1;
		return NULL;
	}
	pthread_mutex_init(&s->rng_mu, NULL);
	mbedtls_ssl_config_init(&s->conf);
	mbedtls_x509_crt_init(&s->crt);
	mbedtls_pk_init(&s->key);
	mbedtls_ctr_drbg_init(&s->drbg);
	mbedtls_entropy_init(&s->entropy);
	int r = mbedtls_ctr_drbg_seed(&s->drbg, mbedtls_entropy_func, &s->entropy, NULL, 0);
	if (r == 0) r = mbedtls_x509_crt_parse_file(&s->crt, cert_path);
	if (r == 0) r = mbedtls_pk_parse_keyfile(&s->key, key_path, NULL, mbedtls_ctr_drbg_random, &s->drbg);
	if (r == 0) r = mbedtls_ssl_config_defaults(&s->conf, MBEDTLS_SSL_IS_SERVER, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
	if (r == 0) {
		mbedtls_ssl_conf_rng(&s->conf, cx_tls_rng, s);
		mbedtls_ssl_conf_authmode(&s->conf, MBEDTLS_SSL_VERIFY_NONE);
		r = mbedtls_ssl_conf_own_cert(&s->conf, &s->crt, &s->key);
	}
	if (r == 0 && tickets_from != NULL && tickets_from->tickets) {
		mbedtls_ssl_conf_session_tickets_cb(&s->conf, mbedtls_ssl_ticket_write, cx_tls_ticket_parse, &tickets_from->ticket);
	} else if (r == 0) {
		mbedtls_ssl_ticket_init(&s->ticket);
		s->tickets = 1;
		r = mbedtls_ssl_ticket_setup(&s->ticket, cx_tls_rng, s, MBEDTLS_CIPHER_AES_256_GCM, CX_TLS_TICKET_LIFETIME_S);
		if (r == 0) {
			mbedtls_ssl_conf_session_tickets_cb(&s->conf, mbedtls_ssl_ticket_write, cx_tls_ticket_parse, &s->ticket);
		}
	}
	if (r == 0 && alpn != NULL && alpn[0] != 0) {
		s->alpn_store = strdup(alpn);
		int n = 0;
		char *save = NULL;
		for (char *t = strtok_r(s->alpn_store, ",", &save); t != NULL && n < 3; t = strtok_r(NULL, ",", &save)) {
			s->alpn[n++] = t;
		}
		s->alpn[n] = NULL;
		r = mbedtls_ssl_conf_alpn_protocols(&s->conf, s->alpn);
	}
	if (r != 0) {
		*err = r;
		cx_tls_server_free(s);
		return NULL;
	}
	*err = 0;
	return s;
}

// cx_tls_conn_new — an ssl context for the accepted NONBLOCKING `fd`; the fd
// stays the caller's (cx_tls_conn_free never closes it).
static cx_tls_conn *cx_tls_conn_new(cx_tls_server *s, int fd, int *err) {
	cx_tls_conn *c = (cx_tls_conn *) calloc(1, sizeof(cx_tls_conn));
	if (c == NULL) {
		*err = -1;
		return NULL;
	}
	pthread_mutex_init(&c->mu, NULL);
	mbedtls_ssl_init(&c->ssl);
	c->net.fd = fd;
	int r = mbedtls_ssl_setup(&c->ssl, &s->conf);
	if (r != 0) {
		*err = r;
		mbedtls_ssl_free(&c->ssl);
		pthread_mutex_destroy(&c->mu);
		free(c);
		return NULL;
	}
	mbedtls_ssl_set_bio(&c->ssl, &c->net, cx_tls_bio_send, cx_tls_bio_recv, NULL);
	*err = 0;
	return c;
}

// cx_tls_conn_handshake — one step: 0 done, 1 wants a readable socket,
// 2 wants a writable one, 3 the connection is busy (try again), < 0 failed.
static int cx_tls_conn_handshake(cx_tls_conn *c) {
	if (pthread_mutex_trylock(&c->mu) != 0) {
		return 3;
	}
	c->reactor_now = 1;
	c->rb_dry = 0;
	cx_tls_cork(c);
	int r = c->hs_done ? 0 : mbedtls_ssl_handshake(&c->ssl);
	if (r == 0 && !c->hs_done && c->cork_len > c->held_len
		&& mbedtls_ssl_get_version_number(&c->ssl) == MBEDTLS_SSL_VERSION_TLS1_3) {
		// the step that read the client's Finished wrote only the session
		// ticket (TLS 1.3: the server's flight went out in an earlier step);
		// the client needs nothing from it before its request, so it waits
		// for the response and leaves in the same send (cx-platform-net#29)
		c->held_len = c->cork_len;
	}
	int f = cx_tls_uncork(c);
	c->reactor_now = 0;
	if (f < 0 && (r == 0 || r == MBEDTLS_ERR_SSL_WANT_READ || r == MBEDTLS_ERR_SSL_WANT_WRITE)) {
		r = f; // the step's flight could not be sent: the peer is gone
	}
	if (r == 0 && !c->hs_done) {
		c->hs_done = 1;
		cx_tls_stats_note(atomic_fetch_add(&cx_tls_handshakes, 1) + 1);
	}
	pthread_mutex_unlock(&c->mu);
	if (r == 0) return 0;
	if (r == MBEDTLS_ERR_SSL_WANT_READ) return 1;
	if (r == MBEDTLS_ERR_SSL_WANT_WRITE) return 2;
	return r < 0 ? r : -1;
}

// cx_tls_conn_read — > 0 bytes read, 0 the peer closed (close_notify or EOF),
// -1 nothing now (errno = EAGAIN; also while a write holds the connection),
// -2 failed (errno = ECONNRESET).
// cx_tls_lock_briefly — the reactor's lock: a write in progress on this
// connection is almost always finishing (the peer has read the response it is
// answering), so wait for it up to ~2 ms in 50 us naps; past that give the
// event back (level-triggered: it fires again) rather than park the reactor
// behind a peer that sends without reading.
static int cx_tls_lock_briefly(cx_tls_conn *c) {
	for (int i = 0; i < 40; i++) {
		if (pthread_mutex_trylock(&c->mu) == 0) {
			return 1;
		}
		struct timespec ts = {0, 50000};
		nanosleep(&ts, NULL);
	}
	return 0;
}

static int cx_tls_conn_read(cx_tls_conn *c, unsigned char *buf, int len) {
	if (!cx_tls_lock_briefly(c)) {
		errno = EAGAIN;
		return -1;
	}
	c->reactor_now = 1;
	c->rb_dry = 0;
	cx_tls_cork(c);
	int r = mbedtls_ssl_read(&c->ssl, buf, (size_t) len);
	int f = cx_tls_uncork(c);
	c->reactor_now = 0;
	if (f < 0 && r < 0 && r != MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) {
		r = f;
	}
	pthread_mutex_unlock(&c->mu);
	if (r > 0) return r;
	if (r == 0 || r == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY) return 0;
	if (r == MBEDTLS_ERR_SSL_WANT_READ || r == MBEDTLS_ERR_SSL_WANT_WRITE
#ifdef MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET
		|| r == MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET
#endif
		) {
		errno = EAGAIN;
		return -1;
	}
	errno = ECONNRESET;
	return -2;
}

// cx_tls_conn_pending — decrypted bytes mbedtls holds that the socket will not
// announce again (a record larger than the last read).
static int cx_tls_conn_pending(cx_tls_conn *c) {
	if (pthread_mutex_trylock(&c->mu) != 0) {
		return 0;
	}
	int n = (int) mbedtls_ssl_get_bytes_avail(&c->ssl) + (int) (c->rb_len - c->rb_off);
	pthread_mutex_unlock(&c->mu);
	return n;
}

static long cx_tls_now_ms(void) {
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long) ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

// cx_tls_conn_write_all — the whole buffer, or 0: the peer reset, or drained
// nothing for `stall_ms` (the cleartext write_all_fd's bound). Holds the
// connection for the whole write: mbedtls wants a WANT_WRITE retried with the
// same arguments and nothing else on the context in between.
static int cx_tls_conn_write_all_mode(cx_tls_conn *c, const unsigned char *buf, int len, int stall_ms, int async) {
	pthread_mutex_lock(&c->mu);
	c->async_now = async;
	int off = 0;
	long stall_from = 0;
	while (off < len) {
		int r = mbedtls_ssl_write(&c->ssl, buf + off, (size_t) (len - off));
		if (r > 0) {
			off += r;
			stall_from = 0;
			continue;
		}
		if (r == MBEDTLS_ERR_SSL_WANT_WRITE || r == MBEDTLS_ERR_SSL_WANT_READ) {
			long now = cx_tls_now_ms();
			if (stall_from == 0) {
				stall_from = now;
			} else if (now - stall_from >= stall_ms) {
				c->async_now = 0;
				pthread_mutex_unlock(&c->mu);
				return 0;
			}
			struct pollfd p;
			p.fd = c->net.fd;
			p.events = r == MBEDTLS_ERR_SSL_WANT_WRITE ? POLLOUT : POLLIN;
			p.revents = 0;
			(void) poll(&p, 1, 10);
			continue;
		}
		c->async_now = 0;
		pthread_mutex_unlock(&c->mu);
		return 0;
	}
	c->async_now = 0;
	pthread_mutex_unlock(&c->mu);
	return 1;
}

static int cx_tls_conn_write_all(cx_tls_conn *c, const unsigned char *buf, int len, int stall_ms) {
	return cx_tls_conn_write_all_mode(c, buf, len, stall_ms, 0);
}

static const char *cx_tls_conn_alpn(cx_tls_conn *c) {
	pthread_mutex_lock(&c->mu);
	const char *p = mbedtls_ssl_get_alpn_protocol(&c->ssl);
	pthread_mutex_unlock(&c->mu);
	return p == NULL ? "" : p;
}

// ── cx-platform-net#21: the darwin sender thread ─────────────────────────────
//
// On darwin every send goes out one at a time (cx_send_guard.h). Under the
// 1,000-client TLS burst the executors that wrote the responses spent ~38 % of
// their time in that queue (the send itself, and the guard's spin and sleep)
// while the reactors idled, so four awake executors capped the row. With
// CX_TLS_TX (darwin's default) an executor's TLS write encrypts and QUEUES the
// records on its connection; ONE sender thread puts every connection's records
// on the wire under the same guard — still one send at a time, which is what
// the loopback needs — and the executor goes back to work. Per connection the
// records leave in the order they were written. A peer whose socket buffer is
// full parks its connection (polled) without holding up the others; a
// connection holding more than CX_TX_CAP bytes makes its writer wait
// (mbedtls WANT_WRITE: the writer's own poll loop). A send error marks the
// connection dead: its queue is dropped and its next write fails. Before a
// connection is freed — and so before its descriptor can be closed and reused
// — cx_tx_drain waits for its queue to empty (5 s at most, then drops it), so
// bytes queued for a descriptor never reach a later connection on the same
// number.
#define CX_TX_CAP (1 << 20)
static cx_ulock cx_tx_lock = CX_ULOCK_INIT;
static cx_tls_conn *cx_tx_ready_head, *cx_tx_ready_tail, *cx_tx_blocked;
static int cx_tx_nblocked;
static atomic_int cx_tx_sleeping;
static pthread_mutex_t cx_tx_sleep_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cx_tx_sleep_cv = PTHREAD_COND_INITIALIZER;
static atomic_int cx_tx_mode; // 0 unread, 1 off, 2 on
static atomic_int cx_tx_started;
// cx-platform-net#29: a drain sleeps here until the sender is done with its
// connection (cx_tx_drain, cx_tx_pub)
static pthread_mutex_t cx_tx_drain_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cx_tx_drain_cv = PTHREAD_COND_INITIALIZER;

static atomic_int cx_tx_direct_mode; // 0 unread, 1 off, 2 on

// cx_tx_direct_on — CX_TLS_TX_DIRECT=0 queues every record for the sender (the
// net#21 shape); the default sends an uncontended record on its writer.
static int cx_tx_direct_on(void) {
	int m = atomic_load(&cx_tx_direct_mode);
	if (m == 0) {
		const char *e = getenv("CX_TLS_TX_DIRECT");
		m = (e != NULL && e[0] == '0') ? 1 : 2;
		atomic_store(&cx_tx_direct_mode, m);
	}
	return m == 2;
}

static int cx_tx_on(void) {
	int m = atomic_load(&cx_tx_mode);
	if (m == 0) {
#if CX_SEND_GUARD_SERIAL
		const char *e = getenv("CX_TLS_TX");
		m = (e != NULL && e[0] == '0') ? 1 : 2;
#else
		m = 1;
#endif
		atomic_store(&cx_tx_mode, m);
	}
	return m == 2;
}

// cx_tx_pub — publish `c`'s queue state for the lock-free readers (under
// cx_tx_lock, at the end of a section that changed it)
static void cx_tx_pub(cx_tls_conn *c) {
	int st = 0;
	if (c->q_head != NULL && !c->dead) st |= CX_TX_PEND;
	if (c->q_head != NULL || c->in_sender || c->queued || c->blocked) st |= CX_TX_BUSY;
	if (c->dead) st |= CX_TX_DEAD;
	// seq_cst with the drain's drain_wait store and tx_st load: either the
	// drain sees the connection idle or this sees the drain waiting
	int old = atomic_exchange_explicit(&c->tx_st, st, memory_order_seq_cst);
	if ((old & CX_TX_BUSY) != 0 && (st & CX_TX_BUSY) == 0 && atomic_load_explicit(&c->drain_wait, memory_order_seq_cst)) {
		pthread_mutex_lock(&cx_tx_drain_mu);
		pthread_cond_broadcast(&cx_tx_drain_cv);
		pthread_mutex_unlock(&cx_tx_drain_mu);
	}
}

static int cx_tx_st(cx_tls_conn *c) {
	return atomic_load_explicit(&c->tx_st, memory_order_acquire);
}

static void cx_tx_ready_push(cx_tls_conn *c) { // under cx_tx_lock
	c->queued = 1;
	c->lnext = NULL;
	if (cx_tx_ready_tail != NULL) {
		cx_tx_ready_tail->lnext = c;
	} else {
		cx_tx_ready_head = c;
	}
	cx_tx_ready_tail = c;
}

static void cx_tx_wake(void) {
	if (atomic_load(&cx_tx_sleeping)) {
		pthread_mutex_lock(&cx_tx_sleep_mu);
		pthread_cond_signal(&cx_tx_sleep_cv);
		pthread_mutex_unlock(&cx_tx_sleep_mu);
	}
}

static void cx_tx_free_queue(cx_tls_conn *c) { // under cx_tx_lock
	cx_tx *t = c->q_head;
	while (t != NULL) {
		cx_tx *n = t->next;
		free(t);
		t = n;
	}
	c->q_head = c->q_tail = NULL;
	c->q_bytes = 0;
}

// cx_tx_unlink — take `c` off whichever list holds it (under cx_tx_lock)
static void cx_tx_unlink(cx_tls_conn *c) {
	if (c->queued) {
		cx_tls_conn *prev = NULL;
		for (cx_tls_conn *p = cx_tx_ready_head; p != NULL; prev = p, p = p->lnext) {
			if (p == c) {
				if (prev) prev->lnext = p->lnext; else cx_tx_ready_head = p->lnext;
				if (cx_tx_ready_tail == p) cx_tx_ready_tail = prev;
				break;
			}
		}
		c->queued = 0;
	}
	if (c->blocked) {
		cx_tls_conn *prev = NULL;
		for (cx_tls_conn *p = cx_tx_blocked; p != NULL; prev = p, p = p->lnext) {
			if (p == c) {
				if (prev) prev->lnext = p->lnext; else cx_tx_blocked = p->lnext;
				cx_tx_nblocked--;
				break;
			}
		}
		c->blocked = 0;
	}
}

// cx_tx_serve — put `c`'s queue on the wire until it empties, the socket
// fills (park it) or fails (drop it). Called by the sender with c->in_sender.
static void cx_tx_serve(cx_tls_conn *c) {
	for (;;) {
		cx_ulock_lock(&cx_tx_lock);
		cx_tx *t = c->q_head;
		if (t == NULL && c->shut_wr && !c->dead) {
			// the FIN the executor handed over (cx_tx_shut_after): still in
			// the sender's hands, so no close of the descriptor can come first
			c->shut_wr = 0;
			cx_ulock_unlock(&cx_tx_lock);
			(void) shutdown(c->net.fd, SHUT_WR);
			continue;
		}
		if (t == NULL || c->dead) {
			c->shut_wr = 0;
			c->in_sender = 0;
			if (c->q_head != NULL && !c->dead && !c->queued) {
				cx_tx_ready_push(c);
			}
			cx_tx_pub(c);
			cx_ulock_unlock(&cx_tx_lock);
			return;
		}
		cx_ulock_unlock(&cx_tx_lock);
		long n = cx_send_guarded(c->net.fd, t->data + t->off, t->len - t->off);
		if (n > 0) {
			t->off += (size_t) n;
			if (t->off == t->len) {
				cx_ulock_lock(&cx_tx_lock);
				c->q_head = t->next;
				if (c->q_head == NULL) c->q_tail = NULL;
				c->q_bytes -= t->len;
				cx_tx_pub(c);
				cx_ulock_unlock(&cx_tx_lock);
				free(t);
			}
			// a drain that gave up marked it dead while we sent: the queue is
			// ours to drop (it never frees what the sender holds)
			continue;
		}
		if (n < 0 && errno == EINTR) {
			continue;
		}
		cx_ulock_lock(&cx_tx_lock);
		c->in_sender = 0;
		if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
			c->blocked = 1;
			c->lnext = cx_tx_blocked;
			cx_tx_blocked = c;
			cx_tx_nblocked++;
		} else {
			c->dead = 1;
			cx_tx_free_queue(c);
		}
		cx_tx_pub(c);
		cx_ulock_unlock(&cx_tx_lock);
		return;
	}
}

// cx_tx_unblock — poll the parked connections (`ms` at most) and move the
// writable or failed ones back to the ready list
static void cx_tx_unblock(int ms) {
	struct pollfd ps[256];
	cx_tls_conn *cs[256];
	int n = 0;
	cx_ulock_lock(&cx_tx_lock);
	for (cx_tls_conn *p = cx_tx_blocked; p != NULL && n < 256; p = p->lnext) {
		ps[n].fd = p->net.fd;
		ps[n].events = POLLOUT;
		ps[n].revents = 0;
		cs[n++] = p;
	}
	cx_ulock_unlock(&cx_tx_lock);
	if (n == 0) {
		return;
	}
	if (poll(ps, (nfds_t) n, ms) <= 0) {
		return;
	}
	cx_ulock_lock(&cx_tx_lock);
	for (int i = 0; i < n; i++) {
		if (ps[i].revents == 0) continue;
		cx_tls_conn *c = cs[i];
		// still parked? (a drain may have unlinked and freed it meanwhile —
		// it is only freed after it leaves the list, so membership is proof)
		int member = 0;
		for (cx_tls_conn *p = cx_tx_blocked; p != NULL; p = p->lnext) {
			if (p == c) { member = 1; break; }
		}
		if (!member) continue;
		cx_tx_unlink(c);
		cx_tx_ready_push(c);
		cx_tx_pub(c);
	}
	cx_ulock_unlock(&cx_tx_lock);
}

static void *cx_tx_sender(void *arg) {
	(void) arg;
	for (;;) {
		cx_ulock_lock(&cx_tx_lock);
		cx_tls_conn *c = cx_tx_ready_head;
		if (c != NULL) {
			cx_tx_ready_head = c->lnext;
			if (cx_tx_ready_head == NULL) cx_tx_ready_tail = NULL;
			c->queued = 0;
			c->in_sender = 1;
			cx_tx_pub(c);
		}
		int nb = cx_tx_nblocked;
		cx_ulock_unlock(&cx_tx_lock);
		if (c != NULL) {
			cx_tx_serve(c);
			if (nb > 0) cx_tx_unblock(0);
			continue;
		}
		if (nb > 0) {
			cx_tx_unblock(1);
			continue;
		}
		// idle: spin briefly, then sleep until a writer wakes us (eventcount:
		// announce, re-check, sleep; a 10 ms timed wait is the backstop)
		int found = 0;
		for (int i = 0; i < 2000 && !found; i++) {
			CX_SEND_RELAX();
			found = atomic_load_explicit((_Atomic(cx_tls_conn *) *) &cx_tx_ready_head, memory_order_relaxed) != NULL;
		}
		if (found) continue;
		pthread_mutex_lock(&cx_tx_sleep_mu);
		atomic_store(&cx_tx_sleeping, 1);
		cx_ulock_lock(&cx_tx_lock);
		int empty = cx_tx_ready_head == NULL && cx_tx_nblocked == 0;
		cx_ulock_unlock(&cx_tx_lock);
		if (empty) {
			struct timespec ts;
			clock_gettime(CLOCK_REALTIME, &ts);
			ts.tv_nsec += 10 * 1000000;
			if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
			pthread_cond_timedwait(&cx_tx_sleep_cv, &cx_tx_sleep_mu, &ts);
		}
		atomic_store(&cx_tx_sleeping, 0);
		pthread_mutex_unlock(&cx_tx_sleep_mu);
	}
	return NULL;
}

// cx_tx_enqueue — the bio_send of a write in async mode (under c->mu): queue a
// copy of `buf` and report it sent
static int cx_tx_enqueue(cx_tls_conn *c, const unsigned char *buf, size_t len) {
	if (atomic_load(&cx_tx_started) == 0) {
		int z = 0;
		if (atomic_compare_exchange_strong(&cx_tx_started, &z, 1)) {
			pthread_t th;
			pthread_attr_t a;
			pthread_attr_init(&a);
			pthread_attr_setdetachstate(&a, PTHREAD_CREATE_DETACHED);
			if (pthread_create(&th, &a, cx_tx_sender, NULL) != 0) {
				atomic_store(&cx_tx_mode, 1);
			}
			pthread_attr_destroy(&a);
		}
	}
	// cx-platform-net#25: nothing of this connection waits and the send guard is
	// free — the record goes out on its writer now, and only what the socket did
	// not take is queued. Waking the sender for every record cost a sleep and a
	// wake-up per response (and the drain before a close waited on it): at one
	// TLS reactor 3.9 context switches per handshake against 2.0 without the
	// sender. A contended guard (the burst net#21 measured) still queues.
	size_t done = 0;
	if (cx_tx_direct_on()) {
		// lock-free (cx-platform-net#29): only this writer (it holds c->mu)
		// adds to the queue, so an idle state read here cannot be undone by
		// another writer; a stale busy one only queues
		int idle = cx_tx_st(c) == 0;
		if (idle) {
			long r = cx_send_try_guarded(c->net.fd, buf, len);
			if (r == (long) len) {
				return (int) len;
			}
			if (r > 0) {
				done = (size_t) r;
			}
		}
	}
	buf += done;
	size_t want = len;
	len -= done;
	cx_tx *t = (cx_tx *) malloc(sizeof(cx_tx) + len);
	if (t == NULL) {
		return MBEDTLS_ERR_SSL_ALLOC_FAILED;
	}
	t->next = NULL;
	t->len = len;
	t->off = 0;
	memcpy(t->data, buf, len);
	cx_ulock_lock(&cx_tx_lock);
	// past a handed-over FIN (cx_tx_shut_after) nothing more goes out, as
	// after the shutdown(2) it stands for
	if (c->dead || c->shut_wr) {
		cx_ulock_unlock(&cx_tx_lock);
		free(t);
		return MBEDTLS_ERR_NET_CONN_RESET;
	}
	if (c->q_bytes > CX_TX_CAP) {
		cx_ulock_unlock(&cx_tx_lock);
		free(t);
		return MBEDTLS_ERR_SSL_WANT_WRITE;
	}
	if (c->q_tail != NULL) c->q_tail->next = t; else c->q_head = t;
	c->q_tail = t;
	c->q_bytes += len;
	if (!c->queued && !c->in_sender && !c->blocked) {
		cx_tx_ready_push(c);
	}
	cx_tx_pub(c);
	cx_ulock_unlock(&cx_tx_lock);
	cx_tx_wake();
	return (int) want;
}

// cx_tx_pending — records of `c` still queued (its writers hold c->mu, so
// only the sender shrinks the queue meanwhile; a stale non-empty is harmless).
// Read without cx_tx_lock: every record bio_send writes asks this, and the
// global lock here was one of the two every reactor slept on
// (cx-platform-net#29).
static int cx_tx_pending(cx_tls_conn *c) {
	return (cx_tx_st(c) & CX_TX_PEND) != 0;
}

// cx_tx_drain_waits — the times a drain gave up the CPU (a system call:
// sched_yield, a sleep, a wait) before its connection's queue was on the wire
// (cx-platform-net#29: box-p's interposer split, box-p-n29c, read 7.7-12.4
// sched_yield calls per handshake at 16 reactors, all of them here; the tests
// read it).
static atomic_long cx_tx_drain_waits;

// cx_tx_drain — wait (5 s at most) until `c`'s queue is on the wire, then
// make sure the sender no longer holds it; past the bound the queue is
// dropped. Returns 1 when everything went out.
static int cx_tx_drain(cx_tls_conn *c) {
	// lock-free: every connection a reactor or an executor closes asks this
	// first (cx-platform-net#29)
	if ((cx_tx_st(c) & CX_TX_BUSY) == 0) return 1;
	// the sender is usually one send away from done: a short spin that makes
	// no system call
	for (int i = 0; i < 2000; i++) {
		CX_SEND_RELAX();
		if ((cx_tx_st(c) & CX_TX_BUSY) == 0) return 1;
	}
	// then sleep until the section that clears CX_TX_BUSY wakes us
	// (cx_tx_pub); a 50 ms timed wait is the backstop. Under 64 sched_yields
	// and 50 us sleeps this was 7.7-12.4 sched_yield calls per handshake at
	// 16 reactors (box-p-n29c / n29rdc)
	struct timespec dl;
	clock_gettime(CLOCK_REALTIME, &dl);
	dl.tv_sec += 5;
	int done = 0;
	pthread_mutex_lock(&cx_tx_drain_mu);
	atomic_store_explicit(&c->drain_wait, 1, memory_order_seq_cst);
	for (;;) {
		if ((atomic_load_explicit(&c->tx_st, memory_order_seq_cst) & CX_TX_BUSY) == 0) {
			done = 1;
			break;
		}
		struct timespec now, ts;
		clock_gettime(CLOCK_REALTIME, &now);
		if (now.tv_sec > dl.tv_sec || (now.tv_sec == dl.tv_sec && now.tv_nsec >= dl.tv_nsec)) break;
		ts = now;
		ts.tv_nsec += 50 * 1000000;
		if (ts.tv_nsec >= 1000000000) { ts.tv_sec++; ts.tv_nsec -= 1000000000; }
		atomic_fetch_add_explicit(&cx_tx_drain_waits, 1, memory_order_relaxed);
		pthread_cond_timedwait(&cx_tx_drain_cv, &cx_tx_drain_mu, &ts);
	}
	atomic_store_explicit(&c->drain_wait, 0, memory_order_seq_cst);
	pthread_mutex_unlock(&cx_tx_drain_mu);
	if (done) return 1;
	cx_ulock_lock(&cx_tx_lock);
	c->dead = 1;
	cx_tx_unlink(c);
	if (!c->in_sender) {
		cx_tx_free_queue(c);
	}
	cx_tx_pub(c);
	cx_ulock_unlock(&cx_tx_lock);
	for (;;) { // the sender may be inside a send on it right now; it sees dead and lets go
		cx_ulock_lock(&cx_tx_lock);
		int busy = c->in_sender;
		if (!busy) {
			cx_tx_free_queue(c);
			cx_tx_pub(c);
		}
		cx_ulock_unlock(&cx_tx_lock);
		if (!busy) return 0;
		sched_yield();
	}
}

// cx_tx_shut_after — the end of a Connection: close response: its FIN must
// follow every record queued for `c`. Returns 1 when the caller shuts the
// descriptor down for writing now (nothing of `c` is queued or in the
// sender's hands — always so without darwin's sender); 0 when the sender
// does it once the queue is on the wire. The executor that ended the
// response used to drain first (cx_tx_drain): at 16 reactors about one
// condition wait per handshake, the response it had just written still in
// the queue (cx-platform-net#29, box-p-n29drc). A connection the sender
// holds is not freed — and its descriptor not closed — before the sender
// lets go of it (cx_tx_drain), so the FIN never reaches a later connection.
#define CX_TX_SHUT_AFTER 1
static int cx_tx_shut_after(cx_tls_conn *c) {
	atomic_store(&c->fin, 1); // the FIN comes now (the caller's) or after the queue (the sender's)
	if ((cx_tx_st(c) & CX_TX_BUSY) == 0) return 1;
	cx_ulock_lock(&cx_tx_lock);
	int busy = !c->dead && (c->q_head != NULL || c->in_sender || c->queued || c->blocked);
	if (busy) c->shut_wr = 1;
	cx_ulock_unlock(&cx_tx_lock);
	return !busy;
}

// cx_tls_conn_free — a best-effort close_notify (nonblocking: never waits),
// then the context. The descriptor is the caller's to close.
static void cx_tls_conn_free(cx_tls_conn *c) {
	if (c == NULL) {
		return;
	}
	(void) cx_tx_drain(c);
	pthread_mutex_lock(&c->mu);
	if (c->hs_done && !c->dead && !atomic_load(&c->fin)) {
		(void) mbedtls_ssl_close_notify(&c->ssl);
	}
	mbedtls_ssl_free(&c->ssl);
	pthread_mutex_unlock(&c->mu);
	pthread_mutex_destroy(&c->mu);
	free(c->cork);
	free(c->rb);
	free(c);
}
// ── the descriptor table: fd -> its connection (picoev's max_fds) ───────────
// Attach and detach run on the descriptor's owner (its reactor, or the
// executor that performs a deferred close); writers are the executor that
// holds the descriptor or an SSE publisher under the registry lock that the
// close path takes first — so a connection is never freed under a writer.
#define CX_TLS_MAX_FDS 65536
static cx_tls_conn *_Atomic cx_tls_table[CX_TLS_MAX_FDS];

static int cx_tls_fd_attach(void *srv, int fd) {
	if (fd < 0 || fd >= CX_TLS_MAX_FDS) {
		return -1;
	}
	int err = 0;
	cx_tls_conn *c = cx_tls_conn_new((cx_tls_server *) srv, fd, &err);
	if (c == NULL) {
		return err == 0 ? -1 : err;
	}
	cx_tls_conn *old = atomic_exchange(&cx_tls_table[fd], c);
	cx_tls_conn_free(old);
	return 0;
}

static void cx_tls_fd_detach(int fd) {
	if (fd < 0 || fd >= CX_TLS_MAX_FDS) {
		return;
	}
	cx_tls_conn_free(atomic_exchange(&cx_tls_table[fd], NULL));
}

static int cx_tls_fd_handshake(int fd) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	return c == NULL ? -1 : cx_tls_conn_handshake(c);
}

// cx_tls_fd_buffered — bytes the recv bio read ahead for `fd` that the socket
// will not announce again: a record the client pipelined behind the one just
// read (cx-platform-net#29). The reactor that reads the descriptor asks this
// after it answered a request; only that thread reads or changes them.
static int cx_tls_fd_buffered(int fd) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	return c == NULL ? 0 : (int) (c->rb_len - c->rb_off);
}

static int cx_tls_fd_read(int fd, unsigned char *buf, int len) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	if (c == NULL) {
		errno = EBADF;
		return -2;
	}
	return cx_tls_conn_read(c, buf, len);
}

// cx_tls_fd_write — n written, -1 failed, -2 `fd` is not a TLS descriptor.
static int cx_tls_fd_write(int fd, const void *buf, int n, int stall_ms) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	if (c == NULL) {
		return -2;
	}
	return cx_tls_conn_write_all(c, (const unsigned char *) buf, n, stall_ms) ? n : -1;
}

// cx_tls_fd_write_tx — cx_tls_fd_write for an executor's (or a publisher's)
// response: on darwin (CX_TLS_TX, the default there) the records go to the
// sender thread instead of the wire (cx_tx_enqueue).
static int cx_tls_fd_write_tx(int fd, const void *buf, int n, int stall_ms) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	if (c == NULL) {
		return -2;
	}
	return cx_tls_conn_write_all_mode(c, (const unsigned char *) buf, n, stall_ms, cx_tx_on()) ? n : -1;
}

// cx_tls_fd_flush — wait until every record queued for `fd` is on the wire
// (before a shutdown(2) that must follow the response); a no-op for a
// descriptor that is not TLS
static void cx_tls_fd_flush(int fd) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	if (c != NULL) {
		(void) cx_tx_drain(c);
	}
}

// cx_tls_fd_shut_after — cx_tx_shut_after for `fd`: 1, the caller shuts it
// down for writing now (not a TLS descriptor, or nothing queued); 0, the
// sender puts the FIN after the last queued record (cx-platform-net#29)
static int cx_tls_fd_shut_after(int fd) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	return c == NULL ? 1 : cx_tx_shut_after(c);
}

// cx_tls_fd_pending — decrypted bytes (or a partly fetched record) mbedtls
// holds for `fd` that poll() on the socket would not announce again; the h2
// thread a reactor handed the descriptor to waits on this first.
static int cx_tls_fd_pending(int fd) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	if (c == NULL) {
		return 0;
	}
	pthread_mutex_lock(&c->mu);
	// cx-platform-net#29: and what the recv bio read ahead during the handshake
	int n = (int) mbedtls_ssl_get_bytes_avail(&c->ssl) + mbedtls_ssl_check_pending(&c->ssl) + (int) (c->rb_len - c->rb_off);
	pthread_mutex_unlock(&c->mu);
	return n;
}

static const char *cx_tls_fd_alpn(int fd) {
	cx_tls_conn *c = fd < 0 || fd >= CX_TLS_MAX_FDS ? NULL : atomic_load(&cx_tls_table[fd]);
	return c == NULL ? "" : cx_tls_conn_alpn(c);
}
#endif
