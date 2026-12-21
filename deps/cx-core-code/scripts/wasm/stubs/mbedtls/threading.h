/* WASM stub: <mbedtls/threading.h>.
 *
 * Pulled in since v0.16.0 by net.mbedtls via vcx/platform/store_remote_ftp.v  (version-literal-ok)
 * (the FTPS store remote). V's mbedtls.c.v includes this header
 * unconditionally, but everything it declares is only used under
 * _WIN32 + MBEDTLS_THREADING_ALT (the inserted mbedtls_threading.h
 * makes v_mbedtls_threading_setup a no-op everywhere else), so the
 * wasm build needs only the header to exist. */
#ifndef CX_WASM_STUB_MBEDTLS_THREADING_H
#define CX_WASM_STUB_MBEDTLS_THREADING_H

#include "_cx_stub_common.h"

void mbedtls_threading_set_alt(void (*mutex_init)(mbedtls_threading_mutex_t *),
                               void (*mutex_free)(mbedtls_threading_mutex_t *),
                               int (*mutex_lock)(mbedtls_threading_mutex_t *),
                               int (*mutex_unlock)(mbedtls_threading_mutex_t *));

#endif /* CX_WASM_STUB_MBEDTLS_THREADING_H */
