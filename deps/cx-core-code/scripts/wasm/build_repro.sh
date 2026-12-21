#!/usr/bin/env bash
# Regression-test harness for the v0.7.5 vmemcpy / wasm32 fix.  (version-literal-ok)
# See tests/wasm/option_repro.v for context.
#
# Pipeline: third_party/v/v -d wasm32_emcc -os linux -gc none
# -shared → emcc → Node. The exported probe_to_cx() must return
# "OK_single_hello". Anything else means the V `vmemcpy` low-
# address guard is dropping legitimate copies again (e.g. the
# patched V at third_party/v/ was rebuilt without the patch).
#
# Usage: ./scripts/wasm/build_repro.sh
#        node -e '...' (see end-of-file invocation block)

set -euo pipefail
cd "$(dirname "$0")/../.."

OUTDIR=dist/wasm
TMPDIR_BUILD="${TMPDIR:-/tmp}/cx_wasm_repro.$$"
mkdir -p "$OUTDIR" "$TMPDIR_BUILD"
trap 'rm -rf "$TMPDIR_BUILD"' EXIT

V_BIN="${V_BIN:-$(test -x third_party/v/v && echo third_party/v/v || echo v)}"
echo "[build-repro] using V at: $V_BIN"
"$V_BIN" -d wasm32_emcc -os linux -gc none -shared \
  -o "$TMPDIR_BUILD/repro.c" tests/wasm/option_repro.v

emcc "$TMPDIR_BUILD/repro.c" \
  -o "$OUTDIR/option_repro.js" \
  -include signal.h \
  -I scripts/wasm/stubs \
  -I scripts/wasm/stubs/sys \
  -Wno-implicit-function-declaration \
  -Wno-int-conversion \
  -Wno-pointer-sign \
  -Wno-incompatible-pointer-types \
  -sEXPORTED_FUNCTIONS='["_probe_to_cx","__vinit","__vcleanup","_malloc","_free"]' \
  -sEXPORTED_RUNTIME_METHODS='["UTF8ToString"]' \
  -sMODULARIZE=1 \
  -sEXPORT_NAME=createReproModule \
  -sINITIAL_MEMORY=16777216 \
  -sALLOW_MEMORY_GROWTH=1 \
  --no-entry 2>&1 | tail -2

echo "[build-repro] running regression test in Node…"
node -e "$(cat <<'EOF'
import('module').then(m => {
  const require = m.createRequire(import.meta.url)
  const create = require('./dist/wasm/option_repro.js')
  create().then(M => {
    if (M.__vinit) M.__vinit(0, 0)
    const got = M.UTF8ToString(M._probe_to_cx())
    const expected = 'OK_single_hello'
    if (got === expected) {
      console.log('PASS: probe_to_cx → ' + got)
      process.exit(0)
    } else {
      console.error('FAIL: probe_to_cx → ' + got + ' (expected ' + expected + ')')
      console.error('      vmemcpy low-address guard is dropping copies again.')
      console.error('      Check third_party/v/vlib/builtin/cfns_wrapper.c.v and')
      console.error('      ensure the patched V was rebuilt (cd third_party/v && ./v self).')
      process.exit(1)
    }
  })
})
EOF
)"
