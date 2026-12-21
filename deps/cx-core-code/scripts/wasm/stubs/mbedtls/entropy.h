/* WASM stub for <mbedtls/entropy.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_ENTROPY_H
#define CX_WASM_STUB_MBEDTLS_ENTROPY_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_entropy_init(mbedtls_entropy_context *ctx);
void mbedtls_entropy_free(mbedtls_entropy_context *ctx);
int  mbedtls_entropy_func(void *data, unsigned char *output, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_ENTROPY_H */
