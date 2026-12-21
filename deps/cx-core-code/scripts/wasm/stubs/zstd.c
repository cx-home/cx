/* WASM stub for `compress.zstd` (V's bundled zstd).
 *
 * The 16-symbol playground surface (cx_eval, cx_to_*, cx_canonical,
 * cx_hash) does not exercise data_bin chunked-table streaming or
 * row-group compression, which are the only cx paths that reach
 * zstd. The V-emitted C still references the ZSTD_* symbols
 * statically because `compress.zstd` is imported into cx;
 * this stub satisfies the link without dragging the full ~300KB
 * zstd amalgamation into the WASM artifact.
 *
 * If a future WASM build adds the data_bin
 * streaming surface, the stub is replaced with the real zstd
 * vendored source (emcc compiles it cleanly) and these returns
 * change shape.
 */

#include <stddef.h>
#include <stdint.h>
#include <string.h>

typedef unsigned long size_t_zstd;

/* Opaque context handles. V's emitted C references these as
 * `struct ZSTD_CCtx *` / `struct ZSTD_DCtx *`, so the struct tags
 * must match exactly (no typedef indirection). */
struct ZSTD_CCtx { int unused; };
struct ZSTD_DCtx { int unused; };
typedef struct ZSTD_CCtx ZSTD_CCtx;
typedef struct ZSTD_DCtx ZSTD_DCtx;

/* Diagnostic / version surface — returns honest stub identifiers. */
unsigned ZSTD_versionNumber(void) { return 0; }
const char *ZSTD_versionString(void) { return "wasm-stub (zstd not linked)"; }
int ZSTD_isError(size_t code) { (void)code; return 1; }
const char *ZSTD_getErrorName(size_t code) {
  (void)code;
  return "cx-err:zstd-unavailable-in-wasm-build";
}

/* Level negotiation — returns sentinel values so any V-level check
 * `if level < ZSTD_minCLevel() ...` falls through to error rather
 * than into the compress/decompress hot path. */
int ZSTD_minCLevel(void) { return 0; }
int ZSTD_maxCLevel(void) { return 0; }
int ZSTD_defaultCLevel(void) { return 0; }

/* Bound computation — returns 0 to signal failure / no-allocation. */
size_t ZSTD_compressBound(size_t srcSize) { (void)srcSize; return 0; }

/* The hot path — these are reached only if a caller bypasses
 * `compress: .none` and forces zstd on the chunked-table writer
 * (which the 16-symbol playground surface does not). Returning the
 * sentinel `(size_t)-1` triggers ZSTD_isError() == 1 and the V
 * caller raises a "zstd compress failed" error. */
size_t ZSTD_compress(void *dst, size_t dstCapacity,
                     const void *src, size_t srcSize,
                     int compressionLevel) {
  (void)dst; (void)dstCapacity; (void)src; (void)srcSize; (void)compressionLevel;
  return (size_t)-1;
}

size_t ZSTD_decompress(void *dst, size_t dstCapacity,
                       const void *src, size_t compressedSize) {
  (void)dst; (void)dstCapacity; (void)src; (void)compressedSize;
  return (size_t)-1;
}

size_t ZSTD_getFrameContentSize(const void *src, size_t srcSize) {
  (void)src; (void)srcSize;
  return (size_t)-1;
}

unsigned ZSTD_isFrame(const void *buffer, size_t size) {
  (void)buffer; (void)size;
  return 0;
}

/* Context constructors / destructors — return NULL so V-level
 * null-checks short-circuit to error. */
ZSTD_CCtx *ZSTD_createCCtx(void) { return NULL; }
size_t ZSTD_freeCCtx(ZSTD_CCtx *cctx) { (void)cctx; return 0; }
ZSTD_DCtx *ZSTD_createDCtx(void) { return NULL; }
size_t ZSTD_freeDCtx(ZSTD_DCtx *dctx) { (void)dctx; return 0; }

size_t ZSTD_compressCCtx(ZSTD_CCtx *cctx, void *dst, size_t dstCapacity,
                          const void *src, size_t srcSize,
                          int compressionLevel) {
  (void)cctx; (void)dst; (void)dstCapacity; (void)src; (void)srcSize;
  (void)compressionLevel;
  return (size_t)-1;
}

size_t ZSTD_decompressDCtx(ZSTD_DCtx *dctx, void *dst, size_t dstCapacity,
                            const void *src, size_t srcSize) {
  (void)dctx; (void)dst; (void)dstCapacity; (void)src; (void)srcSize;
  return (size_t)-1;
}

/* Parameter setters / streaming surface — referenced by V's
 * compress.zstd wrapper but never reached at the 16-symbol
 * playground surface. */
size_t ZSTD_CCtx_setParameter(ZSTD_CCtx *cctx, int param, int value) {
  (void)cctx; (void)param; (void)value;
  return (size_t)-1;
}

size_t ZSTD_DCtx_setParameter(ZSTD_DCtx *dctx, int param, int value) {
  (void)dctx; (void)param; (void)value;
  return (size_t)-1;
}

/* Streaming surface (unused by 16-symbol playground; satisfies link).
 * Struct tags match V's emit: `struct ZSTD_inBuffer *`, no _s suffix. */
struct ZSTD_inBuffer { const void *src; size_t size; size_t pos; };
struct ZSTD_outBuffer { void *dst; size_t size; size_t pos; };
typedef struct ZSTD_inBuffer ZSTD_inBuffer;
typedef struct ZSTD_outBuffer ZSTD_outBuffer;

size_t ZSTD_decompressStream(ZSTD_DCtx *dctx, ZSTD_outBuffer *output,
                              ZSTD_inBuffer *input) {
  (void)dctx; (void)output; (void)input;
  return (size_t)-1;
}

/* ZSTD_compress2 — newer one-shot API used by `compress.zstd`. */
size_t ZSTD_compress2(ZSTD_CCtx *cctx, void *dst, size_t dstCapacity,
                      const void *src, size_t srcSize) {
  (void)cctx; (void)dst; (void)dstCapacity; (void)src; (void)srcSize;
  return (size_t)-1;
}
