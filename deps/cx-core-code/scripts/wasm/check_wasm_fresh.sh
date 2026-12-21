#!/usr/bin/env bash
# check_wasm_fresh.sh — the playground engine staleness gate (#992).
#
# WHY THIS EXISTS. dist/ is gitignored, so every checkout carries its own
# wasm artifacts and nothing ever forced them to be re-derived. The
# owner-visible result (issue #992) was a playground running
# `libcx.wasm 0.13.0` against v0.17 teaching examples for five releases:
# the graph pane rendered the 0.13-era emitter's output — `string @size`,
# which mermaid refuses because `@` is not an ATTRIBUTE_WORD — while the
# tree beside it came from the current engine. `make guide` copies
# dist/wasm/ through without rebuilding (that is deliberate: the wasm
# link is minutes, the doc render is seconds), so the reuse was silent.
# It is not silent any more.
#
# TWO INDEPENDENT SIGNALS, because either alone has a blind spot:
#
#   mtime  — every required artifact must be NEWER than the newest input
#            that can change what the engine does: vcx/ sources, the
#            embedded stdlib (stdlib/diagram.cx IS the mermaid emitter,
#            $embed_file'd into the binary), the build script itself, and
#            VERSION. Catches an edit that has not been rebuilt.
#
#   version — the artifact's own `cx_version()` export must equal
#            VERSION. Catches artifacts copied in from another checkout,
#            restored from a backup, or built before a version bump —
#            none of which mtime can see. Probed by actually loading the
#            module under node, so it reports what the ENGINE says about
#            itself, not what a filename suggests.
#
# USAGE
#   check_wasm_fresh.sh [--warn] [--artifacts "a.js b.js"]
#     (default)   exit 1 on staleness — the gate
#     --warn      report loudly, exit 0 — for targets that legitimately
#                 reuse a bundle (`make guide`) but must never do it
#                 quietly
#
# The version probe is skipped (with a note) when node is unavailable or
# when no node-loadable bundle is present; the mtime half always runs.
# A skipped probe is reported, never assumed to have passed.

set -uo pipefail
cd "$(dirname "$0")/../.."

MODE="gate"
ARTIFACTS_OVERRIDE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --warn)      MODE="warn"; shift ;;
    --artifacts) ARTIFACTS_OVERRIDE="${2:-}"; shift 2 ;;
    *) echo "check_wasm_fresh: unknown argument: $1" >&2; exit 2 ;;
  esac
done

OUTDIR="${OUTDIR:-dist/wasm}"

# The bundles `make build-playground` stages. cxlib.js is hand-written
# and copied, so it is checked for presence but carries no engine.
if [ -n "$ARTIFACTS_OVERRIDE" ]; then
  # shellcheck disable=SC2206
  ARTIFACTS=($ARTIFACTS_OVERRIDE)
else
  ARTIFACTS=(libcx-async.js libcx-sync.js cxlib.js)
fi

say()  { echo "[wasm-fresh] $*"; }
fail() { echo "[wasm-fresh] STALE: $*" >&2; }

PROBLEMS=0

# ── missing artifacts ──────────────────────────────────────────
MISSING=()
for a in "${ARTIFACTS[@]}"; do
  [ -f "$OUTDIR/$a" ] || MISSING+=("$OUTDIR/$a")
done
if [ ${#MISSING[@]} -gt 0 ]; then
  fail "artifact(s) absent: ${MISSING[*]}"
  say  "  → run: make build-playground"
  PROBLEMS=$((PROBLEMS + 1))
fi

# ── mtime: newest input vs each artifact ───────────────────────
# `find -newer` is used rather than arithmetic on stat(1), whose flags
# differ between BSD and GNU; -newer is POSIX and needs no parsing.
#
# Every path here can change what the built engine DOES. `scripts/wasm` is
# named file-by-file rather than as a directory for exactly that reason:
# this checker lives there too, and editing the checker must not declare
# the artifacts stale — a gate that invalidates its subject by being
# maintained trains people to ignore it.
INPUT_PATHS=(
  vcx
  stdlib
  VERSION
  scripts/wasm/build_libcx_wasm.sh
  scripts/wasm/cxlib.js
  scripts/wasm/jspi_mode_prejs.js
  scripts/wasm/stubs
)
# The question asked PER ARTIFACT is "does any input file exist that is
# newer than you". The candidates are the TRACKED files under the input
# paths, plus untracked-but-not-ignored SOURCE files (an edit not yet
# committed in a developer loop) — never whatever else happens to sit in
# those trees. Measured (#1170-d's first gate, 2026-09-09 18:57Z): under
# the -j12 storm a sibling lane's `v run` dropped a compiled runner binary
# at vcx/tests/runners/conformance/conformance_run seconds after
# build-playground had linked libcx-async.js, `find -newer` named it as
# "engine source", and the freshness gate red a tree whose engine was
# current. A binary compiled from the sources is not an input to them.
#
# Deliberately NOT "sort every input by mtime and compare the top one":
# `… | xargs ls -t | head -1` SPLITS a large file list across several `ls`
# invocations, each sorted independently, so `head -1` returns the newest
# of whichever batch printed first, and the failure is silent in the
# dangerous direction. A `-nt` test per file needs no sorting.
#
# vcx/target/ is build and test output, never engine source, in every clone:
# code_units_umbrella_test.v writes vcx/target/audit_table_1250.md mid-gate,
# and a clone whose .git/info/exclude did not name vcx/target/ read it as an
# uncommitted source edit and red the playground steps (#476).
input_files() {
  local p
  for p in "${INPUT_PATHS[@]}"; do
    [ -e "$p" ] || continue
    git ls-files -z -- "$p"
    git ls-files -z --others --exclude-standard -- "$p" \
      | tr '\0' '\n' \
      | grep -E '\.(v|c|h|cx|cxd|js|mjs|sh|json|txt|md)$' \
      | grep -v '^vcx/target/' \
      | tr '\n' '\0'
  done
}
newer_than() {
  local artifact="$1" f
  while IFS= read -r -d '' f; do
    [ -f "$f" ] || continue
    if [ "$f" -nt "$artifact" ]; then printf '%s\n' "$f"; return 0; fi
  done < <(input_files)
  return 1
}

STALE=()
STALE_WITNESS=""
for a in "${ARTIFACTS[@]}"; do
  [ -f "$OUTDIR/$a" ] || continue
  if witness="$(newer_than "$OUTDIR/$a")"; then
    STALE+=("$a")
    [ -n "$STALE_WITNESS" ] || STALE_WITNESS="$witness"
  fi
done
if [ ${#STALE[@]} -gt 0 ]; then
  fail "engine source is newer than the built artifact(s): ${STALE[*]}"
  say  "  e.g. this input is newer: $STALE_WITNESS"
  say  "  → run: make build-playground   (or: make guide-wasm, for the docs tree)"
  PROBLEMS=$((PROBLEMS + 1))
fi

# ── version: what the engine says about itself ─────────────────
# cx-private#1701 item 1: the front door passes its VERSION as CX_VERSION_FILE.
WANT="$(cat "${CX_VERSION_FILE:-VERSION}" 2>/dev/null || echo '')"
PROBE_BUNDLE=""
for cand in libcx-sync.js libcx.js; do
  if [ -f "$OUTDIR/$cand" ]; then PROBE_BUNDLE="$OUTDIR/$cand"; break; fi
done

if [ -z "$WANT" ]; then
  say "NOTE: no VERSION file (${CX_VERSION_FILE:-VERSION}) — version probe skipped."
elif ! command -v node >/dev/null 2>&1; then
  say "NOTE: node not on PATH — version probe skipped (mtime check still applied)."
elif [ -z "$PROBE_BUNDLE" ]; then
  # The JSPI bundles (libcx-async / libcx-pthreads) call
  # `new WebAssembly.Suspending(...)` at instantiation and abort under
  # node, so only the plain bundles can be probed here.
  say "NOTE: no node-loadable bundle (libcx-sync.js / libcx.js) — version probe skipped."
else
  GOT="$(node -e '
    const path = require("path");
    const f = require(path.resolve(process.argv[1]));
    f().then(M => { process.stdout.write(M.UTF8ToString(M._cx_version())); process.exit(0); })
       .catch(e => { process.stderr.write(String(e)); process.exit(3); });
  ' "$PROBE_BUNDLE" 2>/dev/null)"
  # The staleness signal is the BASE version; the '-dev' pre-release marker
  # is CO-4 PROVENANCE (a dev-tree build stamps X.Y.Z-dev BY DESIGN — #984),
  # so strip it before comparing. Exact-match here refused every honest dev
  # build the moment the provenance stamp reached the wasm lane.
  # Strip ONLY the trailing -dev marker: a pre-release VERSION carries its own
  # hyphen (0.18.0-pre.1), and cutting at the first one read the v0.18.0-pre.1  (version-literal-ok)
  # bundle as base 0.18.0 and refused a fresh build (#1435).
  GOT_BASE="${GOT%-dev}"
  if [ -z "$GOT" ]; then
    say "NOTE: could not read cx_version() from $PROBE_BUNDLE — version probe inconclusive."
  elif [ "$GOT_BASE" != "$WANT" ]; then
    fail "$PROBE_BUNDLE reports cx_version() = '$GOT' (base '$GOT_BASE'), but VERSION says '$WANT'."
    say  "  This is the #992 defect exactly: the playground would run a '$GOT' engine"
    say  "  against '$WANT' teaching examples."
    say  "  → run: make build-playground"
    PROBLEMS=$((PROBLEMS + 1))
  else
    say "engine version $GOT matches VERSION."
  fi
fi

if [ "$PROBLEMS" -eq 0 ]; then
  say "OK — playground wasm artifacts are current."
  exit 0
fi

if [ "$MODE" = "warn" ]; then
  say "WARNING ONLY (this target reuses the existing bundle by design)."
  say "The playground you are about to ship runs the artifact named above,"
  say "NOT the engine in this tree. Rebuild before publishing."
  exit 0
fi
exit 1
