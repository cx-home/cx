/* WASM stub for <mbedtls/ssl_cache.h>. See _cx_stub_common.h.
 * Included by the V fork's net.mbedtls session.c.v / mbedtls_session.h
 * (TLS session resumption, cx-platform-net#30) since V ef79617281. */
#ifndef CX_WASM_STUB_MBEDTLS_SSL_CACHE_H
#define CX_WASM_STUB_MBEDTLS_SSL_CACHE_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_ssl_cache_init(mbedtls_ssl_cache_context *cache);
void mbedtls_ssl_cache_free(mbedtls_ssl_cache_context *cache);
int  mbedtls_ssl_cache_get(void *data, unsigned char const *session_id,
                           size_t session_id_len, mbedtls_ssl_session *session);
int  mbedtls_ssl_cache_set(void *data, unsigned char const *session_id,
                           size_t session_id_len, const mbedtls_ssl_session *session);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_SSL_CACHE_H */
