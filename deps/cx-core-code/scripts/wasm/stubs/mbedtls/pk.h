/* WASM stub for <mbedtls/pk.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_PK_H
#define CX_WASM_STUB_MBEDTLS_PK_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_pk_init(mbedtls_pk_context *ctx);
void mbedtls_pk_free(mbedtls_pk_context *ctx);
int  mbedtls_pk_parse_key(mbedtls_pk_context *ctx,
                          const unsigned char *key, size_t keylen,
                          const unsigned char *pwd, size_t pwdlen,
                          int (*f_rng)(void *, unsigned char *, size_t),
                          void *p_rng);
int  mbedtls_pk_parse_keyfile(mbedtls_pk_context *ctx,
                              const char *path, const char *password,
                              int (*f_rng)(void *, unsigned char *, size_t),
                              void *p_rng);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_PK_H */
