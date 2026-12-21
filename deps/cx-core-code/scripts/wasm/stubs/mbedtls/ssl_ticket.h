/* WASM stub for <mbedtls/ssl_ticket.h>. See _cx_stub_common.h.
 * Included by the V fork's net.mbedtls session.c.v / mbedtls_session.h
 * (TLS session resumption, cx-platform-net#30) since V ef79617281. */
#ifndef CX_WASM_STUB_MBEDTLS_SSL_TICKET_H
#define CX_WASM_STUB_MBEDTLS_SSL_TICKET_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_ssl_ticket_init(mbedtls_ssl_ticket_context *ctx);
int  mbedtls_ssl_ticket_setup(mbedtls_ssl_ticket_context *ctx,
                              int (*f_rng)(void *, unsigned char *, size_t),
                              void *p_rng, int cipher, uint32_t lifetime);
void mbedtls_ssl_ticket_free(mbedtls_ssl_ticket_context *ctx);
int  mbedtls_ssl_ticket_write(void *p_ticket, const mbedtls_ssl_session *session,
                              unsigned char *start, const unsigned char *end,
                              size_t *tlen, uint32_t *lifetime);
int  mbedtls_ssl_ticket_parse(void *p_ticket, mbedtls_ssl_session *session,
                              unsigned char *buf, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_SSL_TICKET_H */
