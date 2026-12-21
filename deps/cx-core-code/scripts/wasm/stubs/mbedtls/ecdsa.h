/* WASM stub for <mbedtls/ecdsa.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_ECDSA_H
#define CX_WASM_STUB_MBEDTLS_ECDSA_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

int  mbedtls_ecdsa_verify(mbedtls_ecp_group *grp, const unsigned char *buf, size_t blen,
                          const mbedtls_ecp_point *Q, const mbedtls_mpi *r, const mbedtls_mpi *s);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_ECDSA_H */
