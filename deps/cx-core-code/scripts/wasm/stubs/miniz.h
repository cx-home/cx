/* WASM stub for `compress` parent module's miniz dependency (cx wasm build).
 *
 * V's `vlib/compress/compress.c.v` does `#include "miniz.h"` and
 * declares three C bindings:
 *   - tdefl_compress_mem_to_heap   (deflate compress, returns malloc'd buf)
 *   - tinfl_decompress_mem_to_heap (inflate decompress, returns malloc'd buf)
 *   - tinfl_decompress_mem_to_callback (streaming inflate)
 *
 * These are pulled in transitively by `compress.gzip` (imported from
 * stdlib_bytes.v for the gzip-compress/decompress builtins). The
 * playground surface doesn't exercise gzip — but the static C reference
 * still has to satisfy the link.
 *
 * This stub returns NULL / failure for every entry point, mirroring
 * the zstd.c stub pattern. If a future playground surface needs real
 * gzip/deflate in the browser, replace this stub with the vendored
 * miniz.c amalgamation (emcc compiles it cleanly).
 */
#ifndef CX_WASM_STUB_MINIZ_H
#define CX_WASM_STUB_MINIZ_H

#include <stddef.h>
#include <stdlib.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Flag constants (values are arbitrary — never reached at runtime since
 * the stub returns failure immediately). */
#ifndef TDEFL_DEFAULT_MAX_PROBES
#define TDEFL_DEFAULT_MAX_PROBES 128
#endif
#ifndef TDEFL_WRITE_ZLIB_HEADER
#define TDEFL_WRITE_ZLIB_HEADER 0x01000
#endif
#ifndef TINFL_FLAG_PARSE_ZLIB_HEADER
#define TINFL_FLAG_PARSE_ZLIB_HEADER 1
#endif
#ifndef TINFL_FLAG_HAS_MORE_INPUT
#define TINFL_FLAG_HAS_MORE_INPUT 2
#endif

/* Inflate-callback signature matches V's `DecompressCallback`. */
typedef int (*mz_put_buf_func_ptr)(const void *pBuf, int len, void *pUser);

static inline void *
tdefl_compress_mem_to_heap(const void *source_buf,
                           size_t source_buf_len,
                           size_t *out_len,
                           int flags)
{
	(void)source_buf; (void)source_buf_len; (void)flags;
	if (out_len) *out_len = 0;
	return NULL;
}

static inline void *
tinfl_decompress_mem_to_heap(const void *source_buf,
                             size_t source_buf_len,
                             size_t *out_len,
                             int flags)
{
	(void)source_buf; (void)source_buf_len; (void)flags;
	if (out_len) *out_len = 0;
	return NULL;
}

static inline int
tinfl_decompress_mem_to_callback(const void *pIn_buf,
                                 size_t *pIn_buf_size,
                                 mz_put_buf_func_ptr pPut_buf_func,
                                 void *pPut_buf_user,
                                 int flags)
{
	(void)pIn_buf; (void)pPut_buf_func; (void)pPut_buf_user; (void)flags;
	if (pIn_buf_size) *pIn_buf_size = 0;
	return 0; /* failure */
}

#ifdef __cplusplus
}
#endif

#endif /* CX_WASM_STUB_MINIZ_H */
