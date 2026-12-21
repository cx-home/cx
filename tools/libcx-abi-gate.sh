#!/usr/bin/env bash
# tools/libcx-abi-gate.sh — the libcx ABI surface gate (#888).
#
# WHAT CHANGED AND WHY (2026-08-20, UOM-1 rider r4):
# The gate used to diff the FULL `nm` export list against a pinned baseline —
# 714 symbols, of which only 171 were CX's. The other 543 were vendored
# statics: 356 C++-mangled re2/abseil symbols and 187 zstd ones. Those move
# with the C++ toolchain vintage and with any dependency rebuild, so the gate
# would go red with NO change to any CX surface. A gate that cries wolf on
# toolchain churn trains its readers to re-bless the baseline reflexively,
# which is exactly how a REAL ABI break slips through.
#
# The gate now checks the two things that are actually contracts:
#
#   1. THE CX EXPORT SURFACE — symbols named `cx_*` (the documented C ABI,
#      include/cx.h) plus `vgc_*` (the runtime's GC entry points, which the
#      embedding contract exposes). Diffed against a pinned, platform-neutral
#      baseline; ANY addition, removal or rename is a hard failure.
#   2. HEADER/BINARY AGREEMENT — every function declared in include/cx.h is
#      actually exported by the built library. This catches the failure the
#      old gate never could: a declared entry point silently dropped from the
#      build. Comments are stripped before extraction, so a retired symbol
#      discussed in prose (e.g. cx_node_id) is not mistaken for a decl.
#
# Vendored symbols were COUNTED as an advisory until cx-private#1439: the
# link now exports only the surface, so ANY symbol outside cx_/vgc_ fails
# (check 3).
#
# Platform: symbol names are normalized by stripping the Mach-O leading
# underscore, so ONE baseline serves Darwin and Linux. The old gate skipped
# Linux entirely for want of a second baseline; it no longer has to.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIB="${1:-}"
BASELINE="$ROOT/deps/cx-core-code/vcx/tests/runners/abi_gate/libcx_abi_surface.txt"
HEADER="$ROOT/deps/cx-core-code/include/cx.h"

if [ -z "$LIB" ] || [ ! -f "$LIB" ]; then
  echo "libcx-abi-gate FAILED — library artifact not found: ${LIB:-<none given>}"
  exit 1
fi
if [ ! -f "$BASELINE" ]; then
  echo "libcx-abi-gate FAILED — missing baseline $BASELINE"
  exit 1
fi

# ── extract the defined, global export list ────────────────────────────────
case "$(uname -s)" in
  Darwin) RAW="$(nm -gU "$LIB" | awk '{print $3}')" ;;
  *)      RAW="$(nm -D --defined-only "$LIB" | awk '{print $3}')" ;;
esac

NORM="$(printf '%s\n' "$RAW" | sed 's/^_//' | grep -v '^$' | sort -u)"
SURFACE="$(printf '%s\n' "$NORM" | grep -E '^(cx_|vgc_)' | sort)"
VENDORED_COUNT="$(printf '%s\n' "$NORM" | grep -cvE '^(cx_|vgc_)')"

# The EXIT trap names BOTH temp files, but HDR is not assigned until the
# header cross-check below. Under `set -u` an exit inside that window (a
# signal, or a failure in the nm extraction above) made the trap body itself
# error with `HDR: unbound variable` — measured: the trap aborted before
# `rm`, so CUR leaked and no cleanup ran (#949). Pre-initializing every name
# the trap touches keeps the trap total regardless of where the exit lands,
# and stays correct if a third temp file is ever added.
CUR=""; HDR=""
trap 'rm -f "$CUR" "$HDR"' EXIT
CUR="$(mktemp)"
printf '%s\n' "$SURFACE" > "$CUR"

FAIL=0

# ── 1. the CX export surface is pinned ─────────────────────────────────────
if diff -u "$BASELINE" "$CUR" > /tmp/libcx_abi_diff.$$ 2>&1; then
  echo "libcx-abi-gate: CX export surface identical to baseline ($(wc -l < "$CUR" | tr -d ' ') symbols)"
else
  echo "libcx-abi-gate FAILED — the CX export surface changed:"
  cat /tmp/libcx_abi_diff.$$
  echo "  (baseline: deps/cx-core-code/vcx/tests/runners/abi_gate/libcx_abi_surface.txt — re-bless ONLY with a"
  echo "   deliberate ABI change, recorded per the governance versioning rules)"
  FAIL=1
fi
rm -f /tmp/libcx_abi_diff.$$

# ── 2. every declared entry point is exported ──────────────────────────────
HDR="$(mktemp)"
if [ -f "$HEADER" ]; then
  perl -0777 -pe 's{/\*.*?\*/}{}gs; s{//[^\n]*}{}g' "$HEADER" \
    | grep -oE '\bcx_[a-z0-9_]+[[:space:]]*\(' \
    | sed -E 's/[[:space:]]*\($//' | sort -u > "$HDR"
  MISSING="$(comm -23 "$HDR" "$CUR")"
  if [ -n "$MISSING" ]; then
    echo "libcx-abi-gate FAILED — declared in include/cx.h but NOT exported:"
    printf '  %s\n' $MISSING
    FAIL=1
  else
    echo "libcx-abi-gate: header agreement OK ($(wc -l < "$HDR" | tr -d ' ') declared entry points, all exported)"
  fi
else
  echo "libcx-abi-gate: no include/cx.h — header cross-check skipped"
fi

# ── 3. nothing else is exported (cx-private#1439, owner 2026-10-21 (a)) ──────
# The library links with an export list generated from the surface file
# (cx-core-code vcx/Makefile, lib-exports), so the exported set IS the
# surface: a symbol outside it — a V stdlib or runtime internal, a vendored
# re2/abseil/zstd static — is one a consumer could dlsym and come to depend on.
# Before the list, 1,213 symbols shipped at cx-private 6ae511be7 for a surface of 186.
if [ "$VENDORED_COUNT" -gt 0 ]; then
  echo "libcx-abi-gate FAILED — ${VENDORED_COUNT} exported symbol(s) outside the cx_/vgc_ surface (cx-private#1439):"
  printf '%s\n' "$NORM" | grep -vE '^(cx_|vgc_)' | head -20 | sed 's/^/  /'
  echo "  (the link's export list is generated from the surface file; a symbol here means it was not applied)"
  FAIL=1
else
  echo "libcx-abi-gate: exported set == the surface (nothing outside cx_/vgc_ is exported; cx-private#1439)"
fi

# ── 4. the sibling -shared libraries export only cx_/vgc_ too (cx-private#1439) ──
# libcx-core, the embed profile's libcx and libcx_arrow link with the pattern
# list cx_* / vgc_* (cx-core-code vcx/Makefile, lib-exports-glob): each carries a
# subset of the surface, so the check is the prefix, not the surface file. A
# library the build did not make is named, not failed.
TDIR="$(dirname "$LIB")"
for SIB in "$TDIR/libcx-core.dylib" "$TDIR/libcx-core.so" "$TDIR/profiles/embed/libcx.dylib" "$TDIR/profiles/embed/libcx.so" "$TDIR/libcx_arrow.dylib" "$TDIR/libcx_arrow.so"; do
  [ -f "$SIB" ] || continue
  case "$(uname -s)" in
    Darwin) SRAW="$(nm -gU "$SIB" | awk '{print $3}')" ;;
    *)      SRAW="$(nm -D --defined-only "$SIB" | awk '{print $3}')" ;;
  esac
  SNORM="$(printf '%s\n' "$SRAW" | sed 's/^_//' | grep -v '^$' | sort -u)"
  SOUT="$(printf '%s\n' "$SNORM" | grep -cvE '^(cx_|vgc_)')"
  SIN="$(printf '%s\n' "$SNORM" | grep -cE '^(cx_|vgc_)')"
  if [ "$SOUT" -gt 0 ]; then
    echo "libcx-abi-gate FAILED — ${SIB#$ROOT/}: ${SOUT} exported symbol(s) outside cx_/vgc_ (cx-private#1439):"
    printf '%s\n' "$SNORM" | grep -vE '^(cx_|vgc_)' | head -10 | sed 's/^/  /'
    FAIL=1
  else
    echo "libcx-abi-gate: ${SIB#$ROOT/} exports ${SIN} cx_/vgc_ symbol(s) and nothing else (cx-private#1439)"
  fi
done

exit $FAIL
