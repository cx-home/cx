#!/usr/bin/env bash
# check_wasm_fresh_test.sh — cases for check_wasm_fresh.sh's mtime half.
#
# https://github.com/cx-home/cx-core-code/issues/476: vcx/tests/code_units_umbrella_test.v
# writes vcx/target/audit_table_1250.md mid-gate, and the checker read that
# untracked .md as engine source, so test-playground-wasm-traps went red
# whenever test-vcx-code ran before it. vcx/target/ is build output in every
# clone, whatever that clone's .git/info/exclude says.
#
# Each case builds a throwaway git tree holding a copy of the checker, a
# tracked vcx/ source, VERSION and fake bundles, then makes one file newer
# than the bundles and reads the checker's exit code.
#
# USAGE: scripts/wasm/check_wasm_fresh_test.sh   (exit 0 = all cases pass)

set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
CHECKER="$HERE/check_wasm_fresh.sh"

PASS=0
FAIL=0

# make_tree <dir>: a git tree whose bundles are newer than every input.
make_tree() {
  local t="$1"
  mkdir -p "$t/scripts/wasm" "$t/vcx" "$t/stdlib" "$t/dist/wasm"
  cp "$CHECKER" "$t/scripts/wasm/check_wasm_fresh.sh"
  echo "0.0.0" >"$t/VERSION"
  echo "module vcx" >"$t/vcx/engine.v"
  (cd "$t" && git init -q && git add -A \
    && git -c user.name=t -c user.email=t@t commit -q -m tree) || return 1
  touch -t 202001010000 "$t/VERSION" "$t/vcx/engine.v" "$t/scripts/wasm/check_wasm_fresh.sh"
  # Not node-loadable: the version probe reports 'inconclusive' and adds no
  # problem, so only the mtime half decides the exit code.
  local a
  for a in libcx-async.js libcx-sync.js cxlib.js; do
    echo "// fake bundle" >"$t/dist/wasm/$a"
    touch -t 202101010000 "$t/dist/wasm/$a"
  done
}

# newer <dir> <relpath>: write the file with an mtime after the bundles.
newer() {
  mkdir -p "$(dirname "$1/$2")"
  echo "x" >"$1/$2"
  touch -t 202201010000 "$1/$2"
}

# expect <name> <want-rc> <dir>
expect() {
  local name="$1" want="$2" t="$3" out rc
  out="$(OUTDIR="$t/dist/wasm" PATH="/usr/bin:/bin" "$t/scripts/wasm/check_wasm_fresh.sh" 2>&1)"
  rc=$?
  if [ "$rc" -eq "$want" ]; then
    echo "PASS $name (rc $rc)"
    PASS=$((PASS + 1))
  else
    echo "FAIL $name: rc $rc, want $want"
    printf '%s\n' "$out" | sed 's/^/    /'
    FAIL=$((FAIL + 1))
  fi
}

ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wasm-fresh-test.XXXXXX")"
trap 'rm -rf "$ROOT"' EXIT

# 1. Nothing newer: the bundles are current.
t="$ROOT/fresh"; make_tree "$t" || { echo "FAIL setup"; exit 1; }
expect "fresh tree" 0 "$t"

# 2. #476: an untracked vcx/target/x.md newer than the bundles is build
#    output, never engine source.
t="$ROOT/target-md"; make_tree "$t"
newer "$t" vcx/target/x.md
expect "untracked vcx/target/x.md newer than bundles (#476)" 0 "$t"

# 3. Teeth: an untracked .md elsewhere under vcx/ still counts as an
#    uncommitted source edit.
t="$ROOT/src-md"; make_tree "$t"
newer "$t" vcx/notes.md
expect "untracked vcx/notes.md newer than bundles" 1 "$t"

# 4. Teeth: an edited tracked source still reads as stale.
t="$ROOT/tracked"; make_tree "$t"
touch -t 202201010000 "$t/vcx/engine.v"
expect "tracked vcx/engine.v newer than bundles" 1 "$t"

echo "check_wasm_fresh_test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
