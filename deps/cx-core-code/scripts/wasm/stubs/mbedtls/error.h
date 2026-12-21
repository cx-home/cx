/* WASM stub for <mbedtls/error.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_ERROR_H
#define CX_WASM_STUB_MBEDTLS_ERROR_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_strerror(int errnum, char *buffer, size_t buflen);
const char *mbedtls_high_level_strerr(int error_code);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_ERROR_H */
