/* WASM stub for <mbedtls/ctr_drbg.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_CTR_DRBG_H
#define CX_WASM_STUB_MBEDTLS_CTR_DRBG_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_ctr_drbg_init(mbedtls_ctr_drbg_context *ctx);
int  mbedtls_ctr_drbg_seed(mbedtls_ctr_drbg_context *ctx,
                           int (*f_entropy)(void *, unsigned char *, size_t),
                           void *p_entropy,
                           const unsigned char *custom, size_t len);
void mbedtls_ctr_drbg_free(mbedtls_ctr_drbg_context *ctx);
int  mbedtls_ctr_drbg_random(void *p_rng, unsigned char *output, size_t output_len);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_CTR_DRBG_H */
