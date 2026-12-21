/* WASM stub for <mbedtls/ecp.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_ECP_H
#define CX_WASM_STUB_MBEDTLS_ECP_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_ecp_group_init(mbedtls_ecp_group *grp);
void mbedtls_ecp_group_free(mbedtls_ecp_group *grp);
int  mbedtls_ecp_group_load(mbedtls_ecp_group *grp, int id);
void mbedtls_ecp_point_init(mbedtls_ecp_point *pt);
void mbedtls_ecp_point_free(mbedtls_ecp_point *pt);
int  mbedtls_ecp_point_read_binary(const mbedtls_ecp_group *grp, mbedtls_ecp_point *pt,
                                   const unsigned char *buf, size_t ilen);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_ECP_H */
