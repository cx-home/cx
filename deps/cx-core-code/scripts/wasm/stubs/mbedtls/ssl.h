/* WASM stub for <mbedtls/ssl.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_SSL_H
#define CX_WASM_STUB_MBEDTLS_SSL_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_ssl_init(mbedtls_ssl_context *ssl);
int  mbedtls_ssl_setup(mbedtls_ssl_context *ssl, const mbedtls_ssl_config *conf);
void mbedtls_ssl_session_reset(mbedtls_ssl_context *ssl);
void mbedtls_ssl_conf_authmode(mbedtls_ssl_config *conf, int authmode);
void mbedtls_ssl_conf_rng(mbedtls_ssl_config *conf,
                          int (*f_rng)(void *, unsigned char *, size_t),
                          void *p_rng);
void mbedtls_ssl_set_bio(mbedtls_ssl_context *ssl, void *p_bio,
                         int (*f_send)(void *, const unsigned char *, size_t),
                         int (*f_recv)(void *, unsigned char *, size_t),
                         int (*f_recv_timeout)(void *, unsigned char *, size_t, uint32_t));
int  mbedtls_ssl_conf_own_cert(mbedtls_ssl_config *conf,
                               mbedtls_x509_crt *own_cert,
                               mbedtls_pk_context *pk_key);
void mbedtls_ssl_conf_ca_chain(mbedtls_ssl_config *conf,
                               mbedtls_x509_crt *ca_chain,
                               mbedtls_x509_crl *ca_crl);
int  mbedtls_ssl_set_hostname(mbedtls_ssl_context *ssl, const char *hostname);
int  mbedtls_ssl_handshake(mbedtls_ssl_context *ssl);
int  mbedtls_ssl_read(mbedtls_ssl_context *ssl, unsigned char *buf, size_t len);
int  mbedtls_ssl_write(mbedtls_ssl_context *ssl, const unsigned char *buf, size_t len);
void mbedtls_ssl_free(mbedtls_ssl_context *ssl);
void mbedtls_ssl_config_init(mbedtls_ssl_config *conf);
int  mbedtls_ssl_config_defaults(mbedtls_ssl_config *conf, int endpoint,
                                 int transport, int preset);
void mbedtls_ssl_config_free(mbedtls_ssl_config *conf);
void mbedtls_ssl_conf_sni(mbedtls_ssl_config *conf,
                          int (*f_sni)(void *, mbedtls_ssl_context *, const unsigned char *, size_t),
                          void *p_sni);
int  mbedtls_ssl_set_hs_own_cert(mbedtls_ssl_context *ssl,
                                 mbedtls_x509_crt *own_cert,
                                 mbedtls_pk_context *pk_key);
void mbedtls_ssl_conf_read_timeout(mbedtls_ssl_config *conf, uint32_t timeout);
void mbedtls_ssl_conf_handshake_timeout(mbedtls_ssl_config *conf, uint32_t min, uint32_t max);
int  mbedtls_ssl_set_client_transport_id(mbedtls_ssl_context *ssl,
                                         const unsigned char *info, size_t ilen);
const mbedtls_x509_crt *mbedtls_ssl_get_peer_cert(const mbedtls_ssl_context *ssl);
void mbedtls_ssl_set_timer_cb(mbedtls_ssl_context *ssl, void *p_timer,
                              void (*f_set_timer)(void *, uint32_t, uint32_t),
                              int (*f_get_timer)(void *));
void mbedtls_ssl_set_hs_authmode(mbedtls_ssl_context *ssl, int authmode);
void mbedtls_ssl_set_hs_ca_chain(mbedtls_ssl_context *ssl, mbedtls_x509_crt *ca_chain,
                                 mbedtls_x509_crl *ca_crl);
void mbedtls_debug_set_threshold(int threshold);
/* TLS session resumption (session.c.v + mbedtls_session.h of the V fork). */
void mbedtls_ssl_session_init(mbedtls_ssl_session *session);
void mbedtls_ssl_session_free(mbedtls_ssl_session *session);
int  mbedtls_ssl_get_session(const mbedtls_ssl_context *ssl, mbedtls_ssl_session *session);
int  mbedtls_ssl_set_session(mbedtls_ssl_context *ssl, const mbedtls_ssl_session *session);
int  mbedtls_ssl_session_save(const mbedtls_ssl_session *session, unsigned char *buf,
                              size_t buf_len, size_t *olen);
int  mbedtls_ssl_session_load(mbedtls_ssl_session *session, const unsigned char *buf, size_t len);
int  mbedtls_ssl_get_version_number(const mbedtls_ssl_context *ssl);
void mbedtls_ssl_conf_tls13_enable_signal_new_session_tickets(mbedtls_ssl_config *conf,
                                                              int signal_new_session_tickets);
void mbedtls_ssl_conf_session_cache(mbedtls_ssl_config *conf, void *p_cache,
                                    mbedtls_ssl_cache_get_t *f_get_cache,
                                    mbedtls_ssl_cache_set_t *f_set_cache);
void mbedtls_ssl_conf_session_tickets_cb(mbedtls_ssl_config *conf,
                                         mbedtls_ssl_ticket_write_t *f_ticket_write,
                                         mbedtls_ssl_ticket_parse_t *f_ticket_parse,
                                         void *p_ticket);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_SSL_H */
