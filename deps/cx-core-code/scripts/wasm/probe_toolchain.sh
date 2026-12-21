#!/usr/bin/env bash
# Toolchain bring-up probe for v0.7.5 libcx-wasm work (Phase A).  (version-literal-ok)
#
# Verifies the V → C → emcc → WASM pipeline end-to-end, including:
#   - V emits clean C with -os linux -gc none -prealloc -shared
#   - emcc compiles V-emitted C under the WASM target with the
#     required compatibility flags (signal.h include, suppressed
#     pointer-sign / int-conversion / implicit-fn-decl warnings)
#   - Module load + linear-memory string marshalling round-trips
#     correctly: a JS caller can pass a UTF-8 string in via _malloc
#     + stringToUTF8, invoke an exported V function, and read the
#     output string back via UTF8ToString.
#
# Run this any time the V version or emcc version bumps to verify
# the v0.7.5 build path still resolves.  (version-literal-ok)

set -euo pipefail
cd "$(dirname "$0")/../.."

TMPDIR_PROBE="${TMPDIR:-/tmp}/cx_wasm_probe.$$"
mkdir -p "$TMPDIR_PROBE"
trap 'rm -rf "$TMPDIR_PROBE"' EXIT

# Tool versions (recorded for trace; not validated).
echo "[probe] V: $(v --version | head -1)"
echo "[probe] emcc: $(emcc --version 2>&1 | head -1)"
echo "[probe] node: $(node --version)"
echo "[probe] tmpdir: $TMPDIR_PROBE"

# Drop the source + driver into the tmp dir.
cp tests/wasm/echo.v "$TMPDIR_PROBE/echo.v"
cp tests/wasm/echo_driver.mjs "$TMPDIR_PROBE/echo_driver.mjs"

# ── Step 1: V emits C ──────────────────────────────────────────
# -os linux       : strip the macOS-only mach-o/dyld.h path
# -gc none        : drop the Boehm <gc.h> include (we use prealloc)
# -prealloc : arena allocator, no per-object free
# -shared         : library shape; lets us export individual fns
echo "[probe] step 1: V → C"
v -os linux -gc none -prealloc -shared -o "$TMPDIR_PROBE/echo.c" "$TMPDIR_PROBE/echo.v"

# ── Step 2: emcc compiles C → WASM ─────────────────────────────
# -include signal.h          : V's nix-builtin uses signal() without
#                              including <signal.h>; emcc's stricter
#                              C99 mode rejects implicit declarations
# -Wno-implicit-function-declaration / -Wno-int-conversion /
#  -Wno-pointer-sign         : V's emitted C has shape mismatches
#                              that the V-shipped tcc tolerates but
#                              clang flags as errors
# -sEXPORTED_FUNCTIONS=[...]  : public C ABI surface (the libcx subset
# ); _main is required
#                              so V's _vinit() runs at module load
# -sEXPORTED_RUNTIME_METHODS  : cwrap/stringToUTF8/UTF8ToString are
#                              what the JS wrapper needs to marshal
# -sMODULARIZE=1 +
#  -sEXPORT_NAME=createCxModule
#                            : factory-shape module export; matches
#                              the dist/wasm/cxlib.js loader contract
# -sINVOKE_RUN=1             : auto-call _main on instantiation so
#                              V's runtime initializes before any
#                              exported function is invoked
# -sINITIAL_MEMORY=67108864 : 64 MiB; matches default
#                              arena. -prealloc requests a large
#                              upfront allocation that fails against
#                              emcc's default 16 MiB heap.
# -sALLOW_MEMORY_GROWTH=1 +
#  -sMAXIMUM_MEMORY=536870912 : up to 512 MiB if arena grows
echo "[probe] step 2: C → WASM"
emcc "$TMPDIR_PROBE/echo.c" -o "$TMPDIR_PROBE/echo.js" \
  -include signal.h \
  -Wno-implicit-function-declaration \
  -Wno-int-conversion \
  -Wno-pointer-sign \
  -sEXPORTED_FUNCTIONS='["_cx_echo","_cx_input_len","_main","_malloc","_free"]' \
  -sEXPORTED_RUNTIME_METHODS='["ccall","cwrap","stringToUTF8","UTF8ToString","lengthBytesUTF8"]' \
  -sMODULARIZE=1 \
  -sEXPORT_NAME=createCxModule \
  -sINVOKE_RUN=1 \
  -sINITIAL_MEMORY=67108864 \
  -sALLOW_MEMORY_GROWTH=1 \
  -sMAXIMUM_MEMORY=536870912

ls -la "$TMPDIR_PROBE/echo.js" "$TMPDIR_PROBE/echo.wasm"

# ── Step 3: round-trip a string through linear memory ──────────
echo "[probe] step 3: JS ↔ WASM string round-trip"
node "$TMPDIR_PROBE/echo_driver.mjs" "$TMPDIR_PROBE/echo.js"

echo "[probe] OK — v0.7.5 toolchain path validated"  # version-literal-ok
