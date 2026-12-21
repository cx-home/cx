/* WASM stub for <mbedtls/ssl_cookie.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_SSL_COOKIE_H
#define CX_WASM_STUB_MBEDTLS_SSL_COOKIE_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_ssl_cookie_init(mbedtls_ssl_cookie_ctx *ctx);
int  mbedtls_ssl_cookie_setup(mbedtls_ssl_cookie_ctx *ctx,
                              int (*f_rng)(void *, unsigned char *, size_t),
                              void *p_rng);
void mbedtls_ssl_cookie_free(mbedtls_ssl_cookie_ctx *ctx);
int  mbedtls_ssl_cookie_write(void *p_ctx, unsigned char **p, unsigned char *end,
                              const unsigned char *info, size_t ilen);
int  mbedtls_ssl_cookie_check(void *p_ctx, const unsigned char *cookie, size_t clen,
                              const unsigned char *info, size_t ilen);
void mbedtls_ssl_conf_dtls_cookies(mbedtls_ssl_config *conf,
                                   int (*f_cookie_write)(void *, unsigned char **, unsigned char *, const unsigned char *, size_t),
                                   int (*f_cookie_check)(void *, const unsigned char *, size_t, const unsigned char *, size_t),
                                   void *p_cookie);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_SSL_COOKIE_H */
