/* WASM stub: no-op mbedTLS implementations.
 *
 * The CX playground is eval-only — no sockets, no TLS in the browser.
 * vcx/code/{stdlib_http,stdlib_net}.v pull in V's net.mbedtls for native
 * TLS, so the V-emitted C references these symbols; this file resolves
 * the link. None are ever reached at runtime — [?http-service],
 * [$http:serve], and [$net:*] all error with "not available under wasm"
 * before any TLS path runs. Every function here either no-ops or returns
 * a failure sentinel.
 *
 * Compiled into the wasm build ONLY (added to the emcc line in
 * scripts/wasm/build_libcx_wasm.sh). Native builds never see this file. */

#include "mbedtls/ssl.h"
#include "mbedtls/ssl_cookie.h"
#include "mbedtls/net_sockets.h"
#include "mbedtls/ctr_drbg.h"
#include "mbedtls/entropy.h"
#include "mbedtls/x509_crt.h"
#include "mbedtls/pk.h"
#include "mbedtls/timing.h"
#include "mbedtls/error.h"
#include "mbedtls/bignum.h"
#include "mbedtls/ecp.h"
#include "mbedtls/ecdsa.h"
#include "mbedtls/ssl_cache.h"
#include "mbedtls/ssl_ticket.h"
#include "mbedtls/platform_util.h"
#include "mbedtls/threading.h"

#define CX_MBEDTLS_FAIL (-1)

/* ── net_sockets ───────────────────────────────────────────────────── */
void mbedtls_net_init(mbedtls_net_context *ctx) { (void)ctx; }
int  mbedtls_net_connect(mbedtls_net_context *ctx, const char *host,
                         const char *port, int proto) {
    (void)ctx; (void)host; (void)port; (void)proto; return CX_MBEDTLS_FAIL;
}
int  mbedtls_net_bind(mbedtls_net_context *ctx, const char *bind_ip,
                      const char *port, int proto) {
    (void)ctx; (void)bind_ip; (void)port; (void)proto; return CX_MBEDTLS_FAIL;
}
int  mbedtls_net_accept(mbedtls_net_context *bind_ctx,
                        mbedtls_net_context *client_ctx,
                        void *client_ip, size_t buf_size, size_t *ip_len) {
    (void)bind_ctx; (void)client_ctx; (void)client_ip; (void)buf_size; (void)ip_len;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_net_recv(void *ctx, unsigned char *buf, size_t len) {
    (void)ctx; (void)buf; (void)len; return CX_MBEDTLS_FAIL;
}
int  mbedtls_net_send(void *ctx, const unsigned char *buf, size_t len) {
    (void)ctx; (void)buf; (void)len; return CX_MBEDTLS_FAIL;
}
int  mbedtls_net_recv_timeout(void *ctx, unsigned char *buf, size_t len, uint32_t timeout) {
    (void)ctx; (void)buf; (void)len; (void)timeout; return CX_MBEDTLS_FAIL;
}
void mbedtls_net_free(mbedtls_net_context *ctx) { (void)ctx; }

/* ── ssl / ssl_config ──────────────────────────────────────────────── */
void mbedtls_ssl_init(mbedtls_ssl_context *ssl) { (void)ssl; }
int  mbedtls_ssl_setup(mbedtls_ssl_context *ssl, const mbedtls_ssl_config *conf) {
    (void)ssl; (void)conf; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_session_reset(mbedtls_ssl_context *ssl) { (void)ssl; }
void mbedtls_ssl_conf_authmode(mbedtls_ssl_config *conf, int authmode) {
    (void)conf; (void)authmode;
}
void mbedtls_ssl_conf_rng(mbedtls_ssl_config *conf,
                          int (*f_rng)(void *, unsigned char *, size_t),
                          void *p_rng) {
    (void)conf; (void)f_rng; (void)p_rng;
}
void mbedtls_ssl_set_bio(mbedtls_ssl_context *ssl, void *p_bio,
                         int (*f_send)(void *, const unsigned char *, size_t),
                         int (*f_recv)(void *, unsigned char *, size_t),
                         int (*f_recv_timeout)(void *, unsigned char *, size_t, uint32_t)) {
    (void)ssl; (void)p_bio; (void)f_send; (void)f_recv; (void)f_recv_timeout;
}
int  mbedtls_ssl_conf_own_cert(mbedtls_ssl_config *conf,
                               mbedtls_x509_crt *own_cert,
                               mbedtls_pk_context *pk_key) {
    (void)conf; (void)own_cert; (void)pk_key; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_conf_ca_chain(mbedtls_ssl_config *conf,
                               mbedtls_x509_crt *ca_chain,
                               mbedtls_x509_crl *ca_crl) {
    (void)conf; (void)ca_chain; (void)ca_crl;
}
int  mbedtls_ssl_conf_alpn_protocols(mbedtls_ssl_config *conf, const char **protos) {
    (void)conf; (void)protos; return 0;
}
/* cx-platform-net#9: net:dial-tls reads the selected ALPN protocol after the
 * handshake (vlib net.mbedtls SSLConn.negotiated_alpn); no handshake runs here. */
const char *mbedtls_ssl_get_alpn_protocol(const mbedtls_ssl_context *ssl) { (void)ssl; return NULL; }
int  mbedtls_ssl_set_hostname(mbedtls_ssl_context *ssl, const char *hostname) {
    (void)ssl; (void)hostname; return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_handshake(mbedtls_ssl_context *ssl) { (void)ssl; return CX_MBEDTLS_FAIL; }
int  mbedtls_ssl_read(mbedtls_ssl_context *ssl, unsigned char *buf, size_t len) {
    (void)ssl; (void)buf; (void)len; return CX_MBEDTLS_FAIL;
}
/* the pooled connection's pending-bytes probe (vcx/code/net_core_notd_cx_no_pack_http_client.v):
 * TLS never runs in the wasm engine, so nothing is ever pending (cx-core-code#68) */
size_t mbedtls_ssl_get_bytes_avail(const mbedtls_ssl_context *ssl) { (void)ssl; return 0; }
int  mbedtls_ssl_check_pending(const mbedtls_ssl_context *ssl) { (void)ssl; return 0; }
int  mbedtls_ssl_write(mbedtls_ssl_context *ssl, const unsigned char *buf, size_t len) {
    (void)ssl; (void)buf; (void)len; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_free(mbedtls_ssl_context *ssl) { (void)ssl; }
void mbedtls_ssl_config_init(mbedtls_ssl_config *conf) { (void)conf; }
int  mbedtls_ssl_config_defaults(mbedtls_ssl_config *conf, int endpoint,
                                 int transport, int preset) {
    (void)conf; (void)endpoint; (void)transport; (void)preset; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_config_free(mbedtls_ssl_config *conf) { (void)conf; }
void mbedtls_ssl_conf_sni(mbedtls_ssl_config *conf,
                          int (*f_sni)(void *, mbedtls_ssl_context *, const unsigned char *, size_t),
                          void *p_sni) {
    (void)conf; (void)f_sni; (void)p_sni;
}
int  mbedtls_ssl_set_hs_own_cert(mbedtls_ssl_context *ssl,
                                 mbedtls_x509_crt *own_cert,
                                 mbedtls_pk_context *pk_key) {
    (void)ssl; (void)own_cert; (void)pk_key; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_conf_read_timeout(mbedtls_ssl_config *conf, uint32_t timeout) {
    (void)conf; (void)timeout;
}
void mbedtls_ssl_conf_handshake_timeout(mbedtls_ssl_config *conf, uint32_t min, uint32_t max) {
    (void)conf; (void)min; (void)max;
}
int  mbedtls_ssl_set_client_transport_id(mbedtls_ssl_context *ssl,
                                         const unsigned char *info, size_t ilen) {
    (void)ssl; (void)info; (void)ilen; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_set_timer_cb(mbedtls_ssl_context *ssl, void *p_timer,
                              void (*f_set_timer)(void *, uint32_t, uint32_t),
                              int (*f_get_timer)(void *)) {
    (void)ssl; (void)p_timer; (void)f_set_timer; (void)f_get_timer;
}

/* ── ssl_cookie ────────────────────────────────────────────────────── */
void mbedtls_ssl_cookie_init(mbedtls_ssl_cookie_ctx *ctx) { (void)ctx; }
int  mbedtls_ssl_cookie_setup(mbedtls_ssl_cookie_ctx *ctx,
                              int (*f_rng)(void *, unsigned char *, size_t),
                              void *p_rng) {
    (void)ctx; (void)f_rng; (void)p_rng; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_cookie_free(mbedtls_ssl_cookie_ctx *ctx) { (void)ctx; }
int  mbedtls_ssl_cookie_write(void *p_ctx, unsigned char **p, unsigned char *end,
                              const unsigned char *info, size_t ilen) {
    (void)p_ctx; (void)p; (void)end; (void)info; (void)ilen; return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_cookie_check(void *p_ctx, const unsigned char *cookie, size_t clen,
                              const unsigned char *info, size_t ilen) {
    (void)p_ctx; (void)cookie; (void)clen; (void)info; (void)ilen; return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_conf_dtls_cookies(mbedtls_ssl_config *conf,
                                   int (*f_cookie_write)(void *, unsigned char **, unsigned char *, const unsigned char *, size_t),
                                   int (*f_cookie_check)(void *, const unsigned char *, size_t, const unsigned char *, size_t),
                                   void *p_cookie) {
    (void)conf; (void)f_cookie_write; (void)f_cookie_check; (void)p_cookie;
}

/* ── ctr_drbg ──────────────────────────────────────────────────────── */
void mbedtls_ctr_drbg_init(mbedtls_ctr_drbg_context *ctx) { (void)ctx; }
int  mbedtls_ctr_drbg_seed(mbedtls_ctr_drbg_context *ctx,
                           int (*f_entropy)(void *, unsigned char *, size_t),
                           void *p_entropy,
                           const unsigned char *custom, size_t len) {
    (void)ctx; (void)f_entropy; (void)p_entropy; (void)custom; (void)len;
    return CX_MBEDTLS_FAIL;
}
void mbedtls_ctr_drbg_free(mbedtls_ctr_drbg_context *ctx) { (void)ctx; }
int  mbedtls_ctr_drbg_random(void *p_rng, unsigned char *output, size_t output_len) {
    (void)p_rng; (void)output; (void)output_len; return CX_MBEDTLS_FAIL;
}

/* ── entropy ───────────────────────────────────────────────────────── */
void mbedtls_entropy_init(mbedtls_entropy_context *ctx) { (void)ctx; }
void mbedtls_entropy_free(mbedtls_entropy_context *ctx) { (void)ctx; }
int  mbedtls_entropy_func(void *data, unsigned char *output, size_t len) {
    (void)data; (void)output; (void)len; return CX_MBEDTLS_FAIL;
}

/* ── x509 ──────────────────────────────────────────────────────────── */
void mbedtls_x509_crt_init(mbedtls_x509_crt *crt) { (void)crt; }
void mbedtls_x509_crt_free(mbedtls_x509_crt *crt) { (void)crt; }
int  mbedtls_x509_crt_parse(mbedtls_x509_crt *crt, const unsigned char *buf, size_t buflen) {
    (void)crt; (void)buf; (void)buflen; return CX_MBEDTLS_FAIL;
}
int  mbedtls_x509_crt_parse_file(mbedtls_x509_crt *crt, const char *path) {
    (void)crt; (void)path; return CX_MBEDTLS_FAIL;
}

/* ── pk ────────────────────────────────────────────────────────────── */
void mbedtls_pk_init(mbedtls_pk_context *ctx) { (void)ctx; }
void mbedtls_pk_free(mbedtls_pk_context *ctx) { (void)ctx; }
/* #1396: the http client's SPKI pin reads the peer certificate after the
   handshake (cx_tls_spki.c). No socket exists in the wasm build, so there is
   never a peer; NULL is the honest answer and the pin path then refuses. */
const mbedtls_x509_crt *mbedtls_ssl_get_peer_cert(const mbedtls_ssl_context *ssl) { (void)ssl; return 0; }
int  mbedtls_pk_parse_key(mbedtls_pk_context *ctx,
                          const unsigned char *key, size_t keylen,
                          const unsigned char *pwd, size_t pwdlen,
                          int (*f_rng)(void *, unsigned char *, size_t),
                          void *p_rng) {
    (void)ctx; (void)key; (void)keylen; (void)pwd; (void)pwdlen; (void)f_rng; (void)p_rng;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_pk_parse_keyfile(mbedtls_pk_context *ctx,
                              const char *path, const char *password,
                              int (*f_rng)(void *, unsigned char *, size_t),
                              void *p_rng) {
    (void)ctx; (void)path; (void)password; (void)f_rng; (void)p_rng;
    return CX_MBEDTLS_FAIL;
}

/* ── timing ────────────────────────────────────────────────────────── */
void mbedtls_timing_set_delay(void *data, uint32_t int_ms, uint32_t fin_ms) {
    (void)data; (void)int_ms; (void)fin_ms;
}
int  mbedtls_timing_get_delay(void *data) { (void)data; return 0; }

/* ── error ─────────────────────────────────────────────────────────── */
void mbedtls_strerror(int errnum, char *buffer, size_t buflen) {
    (void)errnum;
    if (buffer && buflen) buffer[0] = '\0';
}

/* ── TLS-version conf + close-notify (V net.ssl grew these calls after
 *    the stub was first written; cx #329 wasm revival) ─────────────── */
void mbedtls_ssl_conf_min_tls_version(void *conf, int ver) {
    (void)conf; (void)ver;
}
void mbedtls_ssl_conf_max_tls_version(void *conf, int ver) {
    (void)conf; (void)ver;
}
int mbedtls_ssl_close_notify(void *ssl) { (void)ssl; return 0; }

/* ── ECDSA verify (cx-core-code#156's fast path; #159) ─────────────────
 *    crypto_ec_fast_verify compiles these calls out under wasm32_emcc and
 *    answers none, so the caller's math.big path decides; they are defined
 *    here because wasm-stub-check wants every C.mbedtls_* vcx/ declares to
 *    have a definition. Each fails, so a future caller would fall back too. */
void mbedtls_mpi_init(mbedtls_mpi *X) { (void)X; }
void mbedtls_mpi_free(mbedtls_mpi *X) { (void)X; }
int  mbedtls_mpi_read_binary(mbedtls_mpi *X, const unsigned char *buf, size_t buflen) {
    (void)X; (void)buf; (void)buflen;
    return CX_MBEDTLS_FAIL;
}
void mbedtls_ecp_group_init(mbedtls_ecp_group *grp) { (void)grp; }
void mbedtls_ecp_group_free(mbedtls_ecp_group *grp) { (void)grp; }
int  mbedtls_ecp_group_load(mbedtls_ecp_group *grp, int id) {
    (void)grp; (void)id;
    return CX_MBEDTLS_FAIL;
}
void mbedtls_ecp_point_init(mbedtls_ecp_point *pt) { (void)pt; }
void mbedtls_ecp_point_free(mbedtls_ecp_point *pt) { (void)pt; }
int  mbedtls_ecp_point_read_binary(const mbedtls_ecp_group *grp, mbedtls_ecp_point *pt,
                                   const unsigned char *buf, size_t ilen) {
    (void)grp; (void)pt; (void)buf; (void)ilen;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ecdsa_verify(mbedtls_ecp_group *grp, const unsigned char *buf, size_t blen,
                          const mbedtls_ecp_point *Q, const mbedtls_mpi *r, const mbedtls_mpi *s) {
    (void)grp; (void)buf; (void)blen; (void)Q; (void)r; (void)s;
    return CX_MBEDTLS_FAIL;
}

/* ── TLS session resumption (the V fork's net.mbedtls session.c.v and
 *    mbedtls_session.h since V ef79617281, cx-platform-net#30) ────────
 *    No session is ever made under wasm: every getter fails, so a caller
 *    that asks for a session gets none and a resume is never offered. */
void mbedtls_ssl_session_init(mbedtls_ssl_session *session) { (void)session; }
void mbedtls_ssl_session_free(mbedtls_ssl_session *session) { (void)session; }
int  mbedtls_ssl_get_session(const mbedtls_ssl_context *ssl, mbedtls_ssl_session *session) {
    (void)ssl; (void)session;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_set_session(mbedtls_ssl_context *ssl, const mbedtls_ssl_session *session) {
    (void)ssl; (void)session;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_session_save(const mbedtls_ssl_session *session, unsigned char *buf,
                              size_t buf_len, size_t *olen) {
    (void)session; (void)buf; (void)buf_len;
    if (olen) *olen = 0;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_session_load(mbedtls_ssl_session *session, const unsigned char *buf, size_t len) {
    (void)session; (void)buf; (void)len;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_get_version_number(const mbedtls_ssl_context *ssl) { (void)ssl; return 0; }
void mbedtls_ssl_conf_tls13_enable_signal_new_session_tickets(mbedtls_ssl_config *conf,
                                                              int signal_new_session_tickets) {
    (void)conf; (void)signal_new_session_tickets;
}
void mbedtls_ssl_conf_session_cache(mbedtls_ssl_config *conf, void *p_cache,
                                    mbedtls_ssl_cache_get_t *f_get_cache,
                                    mbedtls_ssl_cache_set_t *f_set_cache) {
    (void)conf; (void)p_cache; (void)f_get_cache; (void)f_set_cache;
}
void mbedtls_ssl_conf_session_tickets_cb(mbedtls_ssl_config *conf,
                                         mbedtls_ssl_ticket_write_t *f_ticket_write,
                                         mbedtls_ssl_ticket_parse_t *f_ticket_parse,
                                         void *p_ticket) {
    (void)conf; (void)f_ticket_write; (void)f_ticket_parse; (void)p_ticket;
}
void mbedtls_ssl_cache_init(mbedtls_ssl_cache_context *cache) { (void)cache; }
void mbedtls_ssl_cache_free(mbedtls_ssl_cache_context *cache) { (void)cache; }
int  mbedtls_ssl_cache_get(void *data, unsigned char const *session_id,
                           size_t session_id_len, mbedtls_ssl_session *session) {
    (void)data; (void)session_id; (void)session_id_len; (void)session;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_cache_set(void *data, unsigned char const *session_id,
                           size_t session_id_len, const mbedtls_ssl_session *session) {
    (void)data; (void)session_id; (void)session_id_len; (void)session;
    return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_ticket_init(mbedtls_ssl_ticket_context *ctx) { (void)ctx; }
int  mbedtls_ssl_ticket_setup(mbedtls_ssl_ticket_context *ctx,
                              int (*f_rng)(void *, unsigned char *, size_t),
                              void *p_rng, int cipher, uint32_t lifetime) {
    (void)ctx; (void)f_rng; (void)p_rng; (void)cipher; (void)lifetime;
    return CX_MBEDTLS_FAIL;
}
void mbedtls_ssl_ticket_free(mbedtls_ssl_ticket_context *ctx) { (void)ctx; }
int  mbedtls_ssl_ticket_write(void *p_ticket, const mbedtls_ssl_session *session,
                              unsigned char *start, const unsigned char *end,
                              size_t *tlen, uint32_t *lifetime) {
    (void)p_ticket; (void)session; (void)start; (void)end;
    if (tlen) *tlen = 0;
    if (lifetime) *lifetime = 0;
    return CX_MBEDTLS_FAIL;
}
int  mbedtls_ssl_ticket_parse(void *p_ticket, mbedtls_ssl_session *session,
                              unsigned char *buf, size_t len) {
    (void)p_ticket; (void)session; (void)buf; (void)len;
    return CX_MBEDTLS_FAIL;
}
void mbedtls_platform_zeroize(void *buf, size_t len) {
    volatile unsigned char *p = (volatile unsigned char *)buf;
    while (p && len--) *p++ = 0;
}

/* ── declared by the V fork's net.mbedtls, reached only natively ────── */
void mbedtls_ssl_set_hs_authmode(mbedtls_ssl_context *ssl, int authmode) {
    (void)ssl; (void)authmode;
}
void mbedtls_ssl_set_hs_ca_chain(mbedtls_ssl_context *ssl, mbedtls_x509_crt *ca_chain,
                                 mbedtls_x509_crl *ca_crl) {
    (void)ssl; (void)ca_chain; (void)ca_crl;
}
void mbedtls_debug_set_threshold(int threshold) { (void)threshold; }
const char *mbedtls_high_level_strerr(int error_code) { (void)error_code; return NULL; }
void mbedtls_threading_set_alt(void (*mutex_init)(mbedtls_threading_mutex_t *),
                               void (*mutex_free)(mbedtls_threading_mutex_t *),
                               int (*mutex_lock)(mbedtls_threading_mutex_t *),
                               int (*mutex_unlock)(mbedtls_threading_mutex_t *)) {
    (void)mutex_init; (void)mutex_free; (void)mutex_lock; (void)mutex_unlock;
}
