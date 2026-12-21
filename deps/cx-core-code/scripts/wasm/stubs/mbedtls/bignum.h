/* WASM stub for <mbedtls/bignum.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_BIGNUM_H
#define CX_WASM_STUB_MBEDTLS_BIGNUM_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_mpi_init(mbedtls_mpi *X);
void mbedtls_mpi_free(mbedtls_mpi *X);
int  mbedtls_mpi_read_binary(mbedtls_mpi *X, const unsigned char *buf, size_t buflen);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_BIGNUM_H */
