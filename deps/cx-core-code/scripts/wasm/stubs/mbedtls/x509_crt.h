/* WASM stub for <mbedtls/x509_crt.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_X509_CRT_H
#define CX_WASM_STUB_MBEDTLS_X509_CRT_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_x509_crt_init(mbedtls_x509_crt *crt);
void mbedtls_x509_crt_free(mbedtls_x509_crt *crt);
int  mbedtls_x509_crt_parse(mbedtls_x509_crt *crt, const unsigned char *buf, size_t buflen);
int  mbedtls_x509_crt_parse_file(mbedtls_x509_crt *crt, const char *path);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_X509_CRT_H */
