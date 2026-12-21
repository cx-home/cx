/* WASM stub for <mbedtls/net_sockets.h>. See _cx_stub_common.h. */
#ifndef CX_WASM_STUB_MBEDTLS_NET_SOCKETS_H
#define CX_WASM_STUB_MBEDTLS_NET_SOCKETS_H

#include "_cx_stub_common.h"

#ifdef __cplusplus
extern "C" {
#endif

void mbedtls_net_init(mbedtls_net_context *ctx);
int  mbedtls_net_connect(mbedtls_net_context *ctx, const char *host,
                         const char *port, int proto);
int  mbedtls_net_bind(mbedtls_net_context *ctx, const char *bind_ip,
                      const char *port, int proto);
int  mbedtls_net_accept(mbedtls_net_context *bind_ctx,
                        mbedtls_net_context *client_ctx,
                        void *client_ip, size_t buf_size, size_t *ip_len);
int  mbedtls_net_recv(void *ctx, unsigned char *buf, size_t len);
int  mbedtls_net_send(void *ctx, const unsigned char *buf, size_t len);
int  mbedtls_net_recv_timeout(void *ctx, unsigned char *buf, size_t len, uint32_t timeout);
void mbedtls_net_free(mbedtls_net_context *ctx);

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_NET_SOCKETS_H */
