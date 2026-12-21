/* WASM stub: shared mbedTLS type + constant surface.
 *
 * The CX playground is eval-only — there are no sockets and no TLS in
 * the browser. But vcx/code/stdlib_http.v + stdlib_net.v pull in V's
 * `net.mbedtls` module for native TLS networking, so the V-emitted C
 * (-d wasm32_emcc) still `#include`s the mbedTLS headers and embeds the
 * mbedTLS context structs as by-value struct fields. To let emcc
 * compile + link, this stub provides:
 *   - COMPLETE struct definitions (one dummy member so they have a real
 *     size — V zero-inits them as `(mbedtls_ssl_context){0}` etc.).
 *   - The MBEDTLS_* enum/macro constants the emitted C references.
 *   - The callback typedefs used by the setter prototypes.
 * Function prototypes live in the per-name headers (ssl.h, etc.);
 * no-op definitions live in mbedtls_stub.c. None of these are ever
 * called at runtime — [?http-service]/[$http:serve]/[$net:*] all error
 * with "not available under wasm" before any TLS path is reached.
 *
 * This file is included ONLY in the wasm build (via -I scripts/wasm/stubs).
 * Native builds use the real mbedTLS headers from third_party. */
#ifndef CX_WASM_STUB_MBEDTLS_COMMON_H
#define CX_WASM_STUB_MBEDTLS_COMMON_H

#include <stddef.h> /* size_t */
#include <stdint.h> /* uint32_t */

#ifdef __cplusplus
extern "C" {
#endif

/* ── Context structs (complete, with a dummy member for real size) ─── */
typedef struct mbedtls_net_context { int fd; } mbedtls_net_context;
typedef struct mbedtls_ssl_context { void *_cx_stub; } mbedtls_ssl_context;
typedef struct mbedtls_ssl_config { void *_cx_stub; } mbedtls_ssl_config;
typedef struct mbedtls_ctr_drbg_context { void *_cx_stub; } mbedtls_ctr_drbg_context;
typedef struct mbedtls_entropy_context { void *_cx_stub; } mbedtls_entropy_context;
typedef struct mbedtls_x509_buf { int tag; size_t len; unsigned char *p; } mbedtls_x509_buf;
/* pk_raw is the DER SubjectPublicKeyInfo - what net.md 3.6 `pin` hashes. */
typedef struct mbedtls_x509_crt { void *_cx_stub; mbedtls_x509_buf raw; mbedtls_x509_buf pk_raw; } mbedtls_x509_crt;
typedef struct mbedtls_x509_crl { void *_cx_stub; } mbedtls_x509_crl;
typedef struct mbedtls_pk_context { void *_cx_stub; } mbedtls_pk_context;
typedef struct mbedtls_ssl_cookie_ctx { void *_cx_stub; } mbedtls_ssl_cookie_ctx;
typedef struct mbedtls_timing_delay_context { uint32_t _cx_stub; } mbedtls_timing_delay_context;
/* ECDSA verify (cx-core-code#156's fast path, #159): the calls are compiled out
   under wasm32_emcc, so these exist for the declaration gate only. */
typedef struct mbedtls_ecp_group { void *_cx_stub; } mbedtls_ecp_group;
typedef struct mbedtls_ecp_point { void *_cx_stub; } mbedtls_ecp_point;
typedef struct mbedtls_mpi { void *_cx_stub; } mbedtls_mpi;
/* TLS session resumption (V fork ef79617281's net.mbedtls session.c.v,
   cx-platform-net#30): SSLSession holds an mbedtls_ssl_session by value,
   SSLSessionStore a cache and a ticket context. */
typedef struct mbedtls_ssl_session { void *_cx_stub; } mbedtls_ssl_session;
typedef struct mbedtls_ssl_cache_context { void *_cx_stub; } mbedtls_ssl_cache_context;
typedef struct mbedtls_ssl_ticket_context { void *_cx_stub; } mbedtls_ssl_ticket_context;
typedef int mbedtls_ssl_cache_get_t(void *data, unsigned char const *session_id,
                                    size_t session_id_len, mbedtls_ssl_session *session);
typedef int mbedtls_ssl_cache_set_t(void *data, unsigned char const *session_id,
                                    size_t session_id_len, const mbedtls_ssl_session *session);
typedef int mbedtls_ssl_ticket_write_t(void *p_ticket, const mbedtls_ssl_session *session,
                                       unsigned char *start, const unsigned char *end,
                                       size_t *tlen, uint32_t *lifetime);
typedef int mbedtls_ssl_ticket_parse_t(void *p_ticket, mbedtls_ssl_session *session,
                                       unsigned char *buf, size_t len);
typedef struct mbedtls_threading_mutex_t { void *_cx_stub; } mbedtls_threading_mutex_t;

/* ── Constants referenced by the V-emitted C ───────────────────────── */
#define MBEDTLS_SSL_IS_CLIENT             0
#define MBEDTLS_SSL_IS_SERVER             1
#define MBEDTLS_SSL_TRANSPORT_STREAM      0
#define MBEDTLS_SSL_TRANSPORT_DATAGRAM    1
#define MBEDTLS_SSL_PRESET_DEFAULT        0
#define MBEDTLS_SSL_VERIFY_NONE           0
#define MBEDTLS_SSL_VERIFY_OPTIONAL       1
#define MBEDTLS_SSL_VERIFY_REQUIRED       2
#define MBEDTLS_NET_PROTO_TCP             0
#define MBEDTLS_NET_PROTO_UDP             1
#define MBEDTLS_SSL_TLS1_3_SIGNAL_NEW_SESSION_TICKETS_ENABLED 1
#define MBEDTLS_CIPHER_AES_256_GCM        14

/* mbedTLS error codes are negative; the exact values don't matter
 * because the no-op functions never return them, but the comparisons
 * in the V-emitted C must compile. */
#define MBEDTLS_ERR_SSL_WANT_READ                  (-0x6900)
#define MBEDTLS_ERR_SSL_WANT_WRITE                 (-0x6880)
#define MBEDTLS_ERR_SSL_TIMEOUT                    (-0x6800)
#define MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY          (-0x7880)
#define MBEDTLS_ERR_SSL_HELLO_VERIFY_REQUIRED      (-0x6A80)
#define MBEDTLS_ERR_SSL_RECEIVED_NEW_SESSION_TICKET (-0x7B00)
#define MBEDTLS_ERR_SSL_BUFFER_TOO_SMALL           (-0x6A00)
#define MBEDTLS_ERR_SSL_ALLOC_FAILED               (-0x7F00)
#define MBEDTLS_ERR_NET_POLL_FAILED                (-0x0047)
#define MBEDTLS_ERR_THREADING_BAD_INPUT_DATA       (-0x001C)
/* net_sockets.h: v_mbedtls_net_recv_timeout (the fork's mbedtls_helpers.h
 * since 1ed331fe14, cx-home/v#30) returns it past FD_SETSIZE. */
#define MBEDTLS_ERR_NET_RECV_FAILED                (-0x004C)

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MBEDTLS_COMMON_H */
