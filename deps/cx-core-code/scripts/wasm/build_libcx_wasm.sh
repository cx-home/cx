#!/usr/bin/env bash
# Build libcx.wasm + libcx.js for the playground (Phase C
# audits/playground_gate17_design_v1.md (retired) §D5).
#
# Pipeline:
#   1. V emits C for vcx/cx/ under `-os linux -gc none -shared` with
#      `-d wasm32_emcc`. The os flag strips the macOS-only
#      mach-o/dyld.h path and the Boehm <gc.h> include so the C is
#      portable to emcc's sysroot. The `-d wasm32_emcc` flag activates
#      a small carry-patch in third_party/v/vlib/builtin/cfns_wrapper.c.v
#      that disables the `addr <= 0xFFFF` null-page guard in vmemcpy /
#      vmemmove / vmemcmp / vmemset. That guard is safe on native OSes
#      (which reserve the first 64KB) but silently drops legitimate
#      copies under wasm32-emcc, where linear-memory stack temporaries
#      land at very low addresses.
#   2. We use the patched V at third_party/v/v (which carries the
#      cfns_wrapper.c.v fix plus the existing #27178/#27179/hardened-
#      runtime patches). Falls back to system `v` if the patched
#      build is absent — in which case the P1 bug will reappear.
#   3. em++ compiles the vendored RE2 (the front door's third_party/re2,
#      RE2_SRC to override) and cx-core-data's C shim over it
#      (vcx/deps/re2_shim/re2_shim.cc, RE2_SHIM_DIR to override) — the
#      engine the native build links, so [$re:…] answers in the browser as
#      it does on the CLI (cx-private #1701; this was a stub that refused
#      every pattern) — and emcc links them with the V-emitted C.
#   4. emcc's -I scripts/wasm/stubs path lets V's `#include "zstd.c"`
#      pick up our stub zstd.c (avoids dragging the ~300KB zstd
#      amalgamation into the playground build).
#   5. emcc's -I scripts/wasm/stubs/sys lets the V `os` module's
#      `#include <sys/ptrace.h>` resolve to our stub header.
#
# Outputs:
#   dist/wasm/libcx.wasm   — ~1.7 MB WebAssembly module
#   dist/wasm/libcx.js     — ~176 KB emscripten loader (modularized,
#                             factory shape exporting createCxModule)
#
# Status: the pipeline produces a loadable module.
# Introspection (cx_version, cx_features), conversion
# (cx_to_cx / cx_to_json / cx_to_xml / cx_to_yaml / cx_to_toml /
# cx_to_md / cx_canonical / cx_hash), program-eval
# (cx_code_eval / cx_code_eval_with_len / cx_code_eval_streaming
# per), program-AST introspection (cx_code_ast_json), and
# diagram emission (cx_code_diagram) all flow through the wasm
# build. Atoms / CXPath / multi-arm match / modify all route
# through cx_code_eval transparently.

set -euo pipefail
cd "$(dirname "$0")/../.."

OUTDIR="${OUTDIR:-dist/wasm}"
OUT_NAME="${OUT_NAME:-libcx}"
TMPDIR_BUILD="${TMPDIR:-/tmp}/cx_wasm_build.$$"
mkdir -p "$OUTDIR" "$TMPDIR_BUILD"
trap 'rm -rf "$TMPDIR_BUILD"' EXIT

# ── Step 1: V → C ──────────────────────────────────────────────
# wasm respin: build vcx/code/ (which imports vcx/cx)
# so cx_code_eval* + cx_code_diagram exports land in the same
# emitted C. Routing rationale per vcx/code/cabi.v header.
# Clean up stale outputs from a previous build with the opposite
# SINGLE_FILE setting. Without this, a SINGLE_FILE=1 build leaves
# an old separate libcx.wasm behind in dist/wasm/, which the
# downstream scaffold.sh + Makefile copy-loops then ship into
# docs/guide/ + dist/playground-preview/ as dead bytes (the inline
# loader never fetches it). Symmetric: a SINGLE_FILE=0 build replaces
# both files anyway, so removing them up front is harmless.
rm -f "$OUTDIR/$OUT_NAME.wasm" "$OUTDIR/$OUT_NAME.js"

# XAP_DIR / V's -path — xap composes the platform (RS-24) so it is the build
# entry; several products it imports (store, identity, net/cxnet, mail, db)
# already build only from their deps/<repo>/vcx pin, and K3 (cx-platform-xap's
# own leave) moves xap there too the same way. Derived from ../deps.cxd's
# v-fork rows, the vcx/Makefile shape, rather than assuming every product is
# still a local vcx/<name> sibling.
#
# DEPS_CXD_PATH / DEPS_ROOT_PATH — overridable the same way vcx/Makefile's
# same-named variables are (RULED: RS-12, K7a). This repository's OWN
# deps.cxd only pins what cx-core-code itself needs (cx-core-data); it knows
# nothing of cx-platform-xap/store/db/etc. Once a front door assembles this
# repository as one pin among several siblings under one shared deps/, the
# wasm build's own XAP_DIR entry point (xap composes the WHOLE platform)
# needs every OTHER pin's -path root too, which only the front door's own,
# wider deps.cxd carries. A standalone build of this repository alone never
# reaches xap at all (XAP_DIR falls back to a pin it does not have), so the
# defaults below are exactly this script's pre-override behaviour.
DEPS_CXD_PATH="${DEPS_CXD_PATH:-$(pwd)/deps.cxd}"
DEPS_ROOT_PATH="${DEPS_ROOT_PATH:-$(pwd)/deps}"
CX_DEPS_V_REPOS="$(grep -oE '\[dep [^]]*v-fork=[0-9a-f]+' "$DEPS_CXD_PATH" 2>/dev/null | grep -oE 'repo=[^] ]+' | sed 's/^repo=//')"
CX_DEPS_VPATH=""
for r in $CX_DEPS_V_REPOS; do
  CX_DEPS_VPATH="${CX_DEPS_VPATH:+$CX_DEPS_VPATH|}$DEPS_ROOT_PATH/$r/vcx"
done
XAP_DIR="vcx/xap"
[ -d "$XAP_DIR" ] || XAP_DIR="$DEPS_ROOT_PATH/cx-platform-xap/vcx/xap"
# CX_LIB_ENTRY — a front door's composed entry (cx-core-code#72 step 3,
# RULED: STREAM-1): the module that imports xap AND the front door's own
# registration of the package repositories' bundled sources, which `code` no
# longer embeds. The same entry libcx builds from (vcx/Makefile LIB_ENTRY);
# its parent directory, the front door's vcx/, joins -path so the entry's
# imports resolve. Unset (a standalone build): xap, as before.
CX_EXTRA_VPATH=""
if [ -n "${CX_LIB_ENTRY:-}" ]; then
  XAP_DIR="$CX_LIB_ENTRY"
  CX_EXTRA_VPATH="$(cd "$(dirname "$CX_LIB_ENTRY")" && pwd)"
fi
echo "[build-wasm] step 1: V emit C from $XAP_DIR/ (full engine; I3 split; xap composes the platform since RS-24)"
V_BIN="${V_BIN:-$(test -x third_party/v/v && echo third_party/v/v || echo v)}"
echo "[build-wasm]   using V at: $V_BIN"
# When ASYNCIFY=1 (set below in step 2), also pass `-d asyncify_build`
# to V so cx_wasm_is_asyncify reports the truthful flag. The V-time
# flag is what surfaces the build mode to JS callers — emscripten's
# asyncify symbols are internal wasm exports and not always exposed
# on Module by name.
# Version stamp — mirrors vcx/Makefile's VERSION_DEFINES so the wasm build's
# cx_version() C-ABI export and the _cx_features string report the real release
# version instead of the '0.0.0-dev' fallback. Both derive from the repo-root
# VERSION file (single source of truth per project conventions).
# cx-private#1701 item 1: this repository carries no VERSION of its own — the
# front door that pins it does, and passes its path as CX_VERSION_FILE (as it
# passes DEPS_CXD_PATH); a standalone build reads a VERSION at this root if one
# exists.
CX_VERSION_FILE="${CX_VERSION_FILE:-VERSION}"
CX_VERSION="$(cat "$CX_VERSION_FILE" 2>/dev/null || echo 0.0.0-dev)"
CX_COMMIT="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
CX_BUILD_DATE="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# Release state (#979/CO-4, carried to the library by #984): cx_version() now
# reports `X.Y.Z-dev` unless this build IS the release VERSION names, so the
# wasm artifact must be told which it is. ASKED, never re-derived — `git
# describe --exact-match` against the VERSION tag has exactly ONE implementation
# (vcx/Makefile's CX_RELEASE) and a second one here would be the thing CO-4
# exists to prevent. `dev` when make cannot be consulted: the honest direction.
CX_RELEASE="$(make -s --no-print-directory -C vcx print-CX_RELEASE 2>/dev/null | tail -1 | tr -d '[:space:]')"
case "${CX_RELEASE}" in release|dev) ;; *) CX_RELEASE=dev ;; esac

V_FLAGS=(-d wasm32_emcc -os linux -gc none -shared
         -d cx_version="${CX_VERSION}"
         -d cx_release="${CX_RELEASE}"
         -d cx_commit="${CX_COMMIT}"
         -d cx_build_date="${CX_BUILD_DATE}")
# cx-private#2053: the front door hands the build its own `cx version` headline
# (v<VERSION>-dev+<sha> on a dev tree, the bare tag on a release build) as
# CX_BUILD_VERSION; the wasm-only export cx_wasm_build_version answers it and
# cxlib.version() reports it, so the playground names the head that built it.
# The C ABI's cx_version() keeps the semver identity alone (#984). Unset (a
# standalone build): cxlib.version() falls back to cx_version().
CX_BUILD_VERSION="${CX_BUILD_VERSION:-}"
if [ -n "$CX_BUILD_VERSION" ]; then
  V_FLAGS+=(-d cx_build_version="${CX_BUILD_VERSION}")
fi
if [ -n "$CX_DEPS_VPATH" ]; then
  V_FLAGS=(-path "$(pwd)/vcx|${CX_EXTRA_VPATH:+$CX_EXTRA_VPATH|}${CX_DEPS_VPATH}|@vmodules|@vlib" "${V_FLAGS[@]}")
fi
if [ "${ASYNCIFY:-0}" = "1" ]; then
  V_FLAGS+=(-d asyncify_build)
fi
"$V_BIN" "${V_FLAGS[@]}" -o "$TMPDIR_BUILD/cx_lib.c" "$XAP_DIR/"

# ── Step 2: emcc compile + link ────────────────────────────────
# Exported surface:
# _cx_code_eval + _cx_code_eval_with_len + _cx_code_eval_streaming
# per _cx_code_diagram (gate 17; ERD/CFG auto-detect
# per) + _cx_code_ast_json (program-tree
# introspection) + _cx_code_tree (the
# JSON contract with {kind, loc, ...} fields backing the
# playground Tree View). The surfaces (atoms / CXPath /
# multi-arm match / modify) flow through _cx_code_eval
# transparently. _vinit / _vcleanup let the JS wrapper drive V
# runtime lifecycle explicitly.
#
# `-sSINGLE_FILE=1` base64-embeds the .wasm payload directly into
# libcx.js. The output is one self-contained file (~2.2 MB) that
# loads correctly under file:// as well as http(s):// — browsers
# refuse fetch() of a sibling .wasm file under the file:// scheme,
# so without single-file the playground would 404 when the docs
# tree is opened by double-clicking an HTML page. Tradeoff: the
# JS file grows from ~176 KB to ~2.2 MB and the .wasm sibling
# isn't emitted separately. Pass SINGLE_FILE=0 in the environment
# to force the split-output shape (smaller JS, needs HTTP server).
SINGLE_FILE="${SINGLE_FILE:-1}"

# ASYNCIFY=1 (default 0) instruments the wasm with the emscripten
# Asyncify runtime so calls into emscripten_sleep / usleep / similar
# return control to JS at the wasm-runtime level; JS then schedules a
# setTimeout (or microtask) and re-enters the suspended wasm frame
# when the deadline expires. The net effect for:
#
#   - Bare wall-clock [?sleep DUR] runs on the main browser thread
#     without freezing the UI. The wasm execution suspends, JS event
#     loop continues, and the eval resumes asynchronously.
#   - file:// origins (no http://, no Web Worker available) can run
#     wall-clock examples — the Worker fallback isn't needed.
#
# Cost: ~10% bundle-size and ~10% per-call overhead applied to every
# wasm function (Asyncify transforms every function that might be on
# the stack when an asynchronous call yields). The default build keeps
# ASYNCIFY=0 so libcx.wasm consumers (CLI, bindings) don't pay the
# overhead; only `make build-playground` flips it on for the playground
# bundle.
ASYNCIFY="${ASYNCIFY:-0}"

# ASYNCIFY_MODE selects HOW the suspend/resume capability is provided
# when ASYNCIFY=1 (ignored when ASYNCIFY=0):
#
#   1 (classic, default) — binaryen's Asyncify rewriter instruments
#     every wasm function that might be live across a suspend point.
#     Works in every wasm host, but under emcc 5.0.7 the rewriter
#     costs ~7x host stack per CX eval level: the host RangeError
#     window shrinks from ~71 CX levels (plain build) to ~10-11
#     (measured, node v22 AND Chromium, #930) — shallower than the
#     CX_WASM_HOST_BUDGET guard on some hosts, so stock playground
#     examples died in the diagram walkers. Bundle ~36 MB single-file.
#
#   2 (JSPI) — WebAssembly JS Promise Integration (-sASYNCIFY=2 /
#     -sJSPI). No instrumentation: the engine suspends the wasm stack
#     natively. Sync exports keep full recursion depth (the #319
#     guard trips catchably at ~40 CX levels, measured); bundle drops
#     to ~13 MB single-file. Suspension is only legal through exports
#     wrapped with WebAssembly.promising — cxlib.js wraps the raw
#     cx_code_eval_with_len / cx_code_eval_streaming exports itself
#     (do NOT list them in JSPI_EXPORTS: emscripten would wrap the
#     Module._-prefixed wrappers too and break the sync evalCode
#     path). A wall-clock [?sleep] reached through a plain sync
#     export throws a JS-catchable SuspendError (measured).
#     Requires a JSPI-capable host (Chromium 137+; node 22 lacks it
#     even behind --experimental-wasm-jspi as of 2026-08).
ASYNCIFY_MODE="${ASYNCIFY_MODE:-1}"

ASYNCIFY_FLAGS=()
if [ "$ASYNCIFY" = "1" ] && [ "$ASYNCIFY_MODE" = "2" ]; then
  # JSPI build. cxAsyncifyMode=2 is stamped on the Module object via
  # --pre-js so cxlib.js can pick the JSPI call path (ccall
  # {async:true} is classic-Asyncify plumbing and breaks under JSPI:
  # `TypeError: ret.then is not a function`, measured). wasmExports is
  # exported so cxlib.js can wrap the raw exports with
  # WebAssembly.promising (Module._-prefixed wrappers may be JS
  # createExportWrapper shims under -O0/ASSERTIONS, which
  # WebAssembly.promising rejects).
  ASYNCIFY_FLAGS=(
    -sASYNCIFY=2
    --pre-js scripts/wasm/jspi_mode_prejs.js
  )
elif [ "$ASYNCIFY" = "1" ]; then
  # ASYNCIFY_IMPORTS names the JS imports that the wasm may suspend on;
  # leaving it empty (default) means Asyncify treats every imported
  # function as potentially yielding, which is the safe over-broad
  # choice. With our wasm surface, the only function that needs async
  # behavior is usleep — but the default scan handles that
  # automatically. STACK_SIZE bumped because the Asyncify rewriter
  # increases per-function stack overhead.
  ASYNCIFY_FLAGS=(
    -sASYNCIFY=1
    # V's evaluator has deep call chains (eval_node → eval_directive →
    # eval_par_map → invoke_closure → eval_node → eval_sleep …). The
    # default 4 KB ASYNCIFY_STACK_SIZE overflows on any non-trivial
    # program; 64 KB comfortably accommodates the par-map +
    # [?for :par :yield] examples and leaves headroom.
    -sASYNCIFY_STACK_SIZE=65536
  )
fi

# PTHREADS=1 (default 0) instruments the wasm with emscripten's pthread
# runtime so V's spawn() compiles to real OS threads (mapped to Web
# Workers under the hood; threads share linear memory via
# SharedArrayBuffer). Per, this enables [?map :par]
# [?reduce :par] to actually parallelise in the browser — but ONLY
# under HTTP hosts that send Cross-Origin-Opener-Policy: same-origin
# + Cross-Origin-Embedder-Policy: require-corp (browser-enforced
# cross-origin isolation). file:// and GitHub Pages can't satisfy
# those headers, so the pthreads build won't instantiate there — use
# the async build for those modes (PTHREADS=0).
#
# PTHREAD_POOL_SIZE pre-allocates worker threads at startup; dynamic
# spawn() works without this but each first-spawn pays a worker-
# bootstrap cost. 8 is a reasonable default for a playground demo.
PTHREADS="${PTHREADS:-0}"

PTHREAD_FLAGS=()
if [ "$PTHREADS" = "1" ]; then
  PTHREAD_FLAGS=(
    -sUSE_PTHREADS=1
    -sPTHREAD_POOL_SIZE=8
    # Pthread-shared linear memory requires SharedArrayBuffer; ensure
    # the build links against the pthread runtime even if no V spawn
    # call survives to the wasm export surface (defensive — V's
    # spawn keyword should pull it in, but explicit is safer).
    -sSHARED_MEMORY=1
  )
fi

# RE2 + the shim, compiled for this variant (a PTHREADS=1 link needs every
# object built with -pthread: shared memory needs the atomics feature). The
# sources are the native build's: RE2 vendored at the front door's
# third_party/re2 (DEPS_ROOT_PATH's sibling), the shim in cx-core-data. No
# stub stands in when they are missing — the build stops, naming the path.
RE2_SRC="${RE2_SRC:-$(dirname "$DEPS_ROOT_PATH")/third_party/re2}"
RE2_SHIM_DIR="${RE2_SHIM_DIR:-$DEPS_ROOT_PATH/cx-core-data/vcx/deps/re2_shim}"
if [ ! -f "$RE2_SRC/re2/re2.cc" ]; then
  echo "[build-wasm] ERROR: no RE2 source at $RE2_SRC (set RE2_SRC to the vendored third_party/re2)" >&2
  exit 1
fi
if [ ! -f "$RE2_SHIM_DIR/re2_shim.cc" ]; then
  echo "[build-wasm] ERROR: no RE2 shim at $RE2_SHIM_DIR (set RE2_SHIM_DIR to cx-core-data's vcx/deps/re2_shim)" >&2
  exit 1
fi
RE2_CXXFLAGS=(-std=c++17 -O2 -I "$RE2_SRC" -I "$RE2_SHIM_DIR")
if [ "$PTHREADS" = "1" ]; then
  RE2_CXXFLAGS+=(-pthread)
fi
echo "[build-wasm] step 2a: em++ RE2 ($RE2_SRC) + the shim ($RE2_SHIM_DIR)"
RE2_OBJS=()
for src in util/rune util/strutil re2/bitmap256 re2/bitstate re2/compile re2/dfa \
           re2/filtered_re2 re2/mimics_pcre re2/nfa re2/onepass re2/parse \
           re2/perl_groups re2/prefilter re2/prefilter_tree re2/prog re2/re2 \
           re2/regexp re2/set re2/simplify re2/stringpiece re2/tostring \
           re2/unicode_casefold re2/unicode_groups; do
  obj="$TMPDIR_BUILD/re2_$(echo "$src" | tr / _).o"
  em++ "${RE2_CXXFLAGS[@]}" -c "$RE2_SRC/$src.cc" -o "$obj"
  RE2_OBJS+=("$obj")
done
em++ "${RE2_CXXFLAGS[@]}" -c "$RE2_SHIM_DIR/re2_shim.cc" -o "$TMPDIR_BUILD/cx_re2_shim.o"
RE2_OBJS+=("$TMPDIR_BUILD/cx_re2_shim.o")

echo "[build-wasm] step 2: emcc compile + link (SINGLE_FILE=$SINGLE_FILE ASYNCIFY=$ASYNCIFY ASYNCIFY_MODE=$ASYNCIFY_MODE PTHREADS=$PTHREADS)"
# -DWNOHANG=1: V's os.Process status check emits `waitpid(pid, &status, WNOHANG)`,
# but under the wasm os-flag the V-emitted C never pulls in <sys/wait.h>, so
# WNOHANG is an undeclared identifier (hard error). WNOHANG is 1 on every libc
# (incl. emcc's musl), and waitpid is a no-op stub under wasm (the playground's
# 16-method surface never spawns a process), so defining it to 1 is correct and
# side-effect-free — it just satisfies the compile.
emcc "$TMPDIR_BUILD/cx_lib.c" "${RE2_OBJS[@]}" scripts/wasm/stubs/syscall_stub.c scripts/wasm/stubs/mbedtls_stub.c scripts/wasm/stubs/iowatch_stub.c \
  -o "$OUTDIR/$OUT_NAME.js" \
  -I "$RE2_SHIM_DIR" \
  -lc++ -lc++abi \
  -include signal.h \
  -DWNOHANG=1 \
  -I scripts/wasm/stubs \
  -I scripts/wasm/stubs/sys \
  -Wno-implicit-function-declaration \
  -Wno-int-conversion \
  -Wno-pointer-sign \
  -Wno-incompatible-pointer-types \
  -sEXPORTED_FUNCTIONS='["_cx_to_cx","_cx_to_cx_compact","_cx_to_json","_cx_to_xml","_cx_to_yaml","_cx_to_toml","_cx_to_ast_bin","_cx_code_eval","_cx_code_eval_with_len","_cx_code_eval_streaming","_cx_code_diagram","_cx_code_diagram_with_level","_cx_code_diagram_with_view_level","_cx_code_ast_json","_cx_code_tree","_cx_canonical","_cx_hash","_cx_free","_cx_features","_cx_version","_cx_wasm_set_arena_size","_cx_wasm_reset","_cx_wasm_set_wall_sleep","_cx_wasm_set_manual_clock","_cx_wasm_is_asyncify","_cx_wasm_build_version","__vinit","__vcleanup","_malloc","_free"]' \
  -sEXPORTED_RUNTIME_METHODS='["ccall","cwrap","stringToUTF8","UTF8ToString","lengthBytesUTF8","getValue","setValue","HEAPU8","addFunction","removeFunction","wasmExports"]' \
  -sALLOW_TABLE_GROWTH=1 \
  -sMODULARIZE=1 \
  -sEXPORT_NAME=createCxModule \
  -sINITIAL_MEMORY=67108864 \
  -sALLOW_MEMORY_GROWTH=1 \
  -sMAXIMUM_MEMORY=536870912 \
  -sSTACK_SIZE=8388608 \
  -sSINGLE_FILE="$SINGLE_FILE" \
  ${ASYNCIFY_FLAGS[@]+"${ASYNCIFY_FLAGS[@]}"} \
  ${PTHREAD_FLAGS[@]+"${PTHREAD_FLAGS[@]}"} \
  --no-entry

# ── Step 3: copy hand-written cxlib.js wrapper ─────────────────
echo "[build-wasm] step 3: copy cxlib.js wrapper"
cp scripts/wasm/cxlib.js "$OUTDIR/cxlib.js"

if [ "$SINGLE_FILE" = "1" ]; then
  ls -la "$OUTDIR/$OUT_NAME.js" "$OUTDIR/cxlib.js"
  echo "[build-wasm] OK — $OUT_NAME.js (wasm inlined) + cxlib.js built"
else
  ls -la "$OUTDIR/$OUT_NAME.wasm" "$OUTDIR/$OUT_NAME.js" "$OUTDIR/cxlib.js"
  echo "[build-wasm] OK — $OUT_NAME.wasm + $OUT_NAME.js + cxlib.js built"
fi
