#!/bin/sh
# scripts/pgo_train.sh — the PGO training run (FLAGS-1, cx-home/cx-private#1928, #136).
# Runs the INSTRUMENTED cx (built by `make -C vcx build-pgo`, step 1) over the whole
# conformance corpus (`cx corpus --manual-clock`, the grade `make corpus` runs) and the
# ten Benchmarks Game programs at their recorded small size (scripts/bench_game.sh), so
# the profile covers the evaluator, every stdlib module, the codecs and the collector on
# real shapes; then scripts/pgo/records.cx, which puts volume on the record paths (JSON parse
# and emit, CSV read a record at a time, SQLite selects and inserts, HTML) — without it those
# loops trained cold and the PGO build read JSON 1 KB parse and SQLite SELECT ~12 % under the
# plain -O2 build (cx-private#1928, 22:0xZ 10-13); then documents converted on the command line
# (cx --from=A --to=B over scripts/pgo/documents.cx's two files), whose readers and writers no
# program calls: untrained, they were compiled as cold code and two builds of one tree differed
# by 8 % in instructions on JSON to JSON (https://github.com/cx-home/cx-core-code/issues/464).
# A red shard or a slow program still trains: this run grades nothing.
# What it does NOT do is fail silently (cx-private#2019): every run's output (stdout and stderr) and
# exit status are kept in a scratch file; each run that does not exit 0 is named on stderr with its
# status (a run killed by a signal writes no profile at all — gcc writes its .gcda files and
# clang its .profraw only at a normal exit), the FIRST failing run's output (its last 40 lines)
# is printed, and when NO run exits 0 the script exits 1 after it — an instrumented
# cx that dies on every program (the linux x86-64 release build of 11-10) is a red training
# run here, not an empty profile found later.
#   usage: scripts/pgo_train.sh <instrumented cx>
set -u
CX="${1:?usage: scripts/pgo_train.sh <instrumented cx>}"
[ -x "$CX" ] || { echo "pgo_train: no executable cx at $CX" >&2; exit 2; }
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
LOG="$(mktemp -d "${TMPDIR:-/tmp}/cx-pgo-train.XXXXXX")" || { echo "pgo_train: no scratch directory" >&2; exit 2; }
trap 'rm -rf "$LOG"' EXIT
# The collector picks its marker count by the box's load and by the clock: one tree trained twice
# read vgc_mark_worker_main at 965 M counts in one run and 1.2 M in the next, on a busy box, where
# the parallel collector was then compiled cold (https://github.com/cx-home/cx-core-code/issues/464).
# These two leave the count to the size of the mark alone; the second records.cx run below collects
# with one marker, so that path is trained whatever the sizes. (Every mark forced parallel,
# VGC_MARK_PAR_MIN_US=0, repeats as well but trains the idle markers' waiting loops hottest.)
export VGC_STOP_WEIGH=0 VGC_WALK_LOAD_GATE=0
runs=0 ok=0 failed=0 first=""
# run LABEL CMD...: one training run, its output kept in $LOG/err (overwritten by the next run).
run() {
  label="$1"; shift
  runs=$((runs + 1))
  "$@" >"$LOG/err" 2>&1
  rc=$?
  if [ "$rc" -eq 0 ]; then ok=$((ok + 1)); return 0; fi
  failed=$((failed + 1))
  if [ "$rc" -gt 128 ]; then why="killed by signal $((rc - 128)), no profile from this run"; else why="exit $rc"; fi
  echo "pgo_train: run '$label' did not exit 0 ($why)" >&2
  if [ -z "$first" ]; then first="$label ($why)"; cp "$LOG/err" "$LOG/first.err"; fi
  return 0
}
shards=0
for f in $(find conformance -name '*.cxd' | sort); do
  run "corpus $f" "$CX" corpus --manual-clock "$f"
  shards=$((shards + 1))
done
run "bench_game.sh" env CX_BIN="$CX" CEILING=1000 bash scripts/bench_game.sh
rec="$LOG/records"; mkdir -p "$rec"
run "scripts/pgo/records.cx" "$CX" --allow-read --allow-write --allow-clock scripts/pgo/records.cx "$rec"
run "scripts/pgo/records.cx, one marker" env VGC_MARK_WORKERS=1 "$CX" --allow-read --allow-write --allow-clock scripts/pgo/records.cx "$rec"
docs="$LOG/docs"; mkdir -p "$docs"
run "scripts/pgo/documents.cx" "$CX" --allow-read --allow-write scripts/pgo/documents.cx "$docs"
# convert FROM TO FILE: one document converted as a user converts it; its result is kept as
# $docs/FROM.TO, the input of the routes back.
convert() {
  run "convert $1 to $2" "$CX" "--from=$1" "--to=$2" "$3"
  cp "$LOG/err" "$docs/$1.$2"
}
for to in json yaml xml cx; do convert json "$to" "$docs/orders.json"; done
for from in yaml xml cx; do convert "$from" json "$docs/json.$from"; done
convert csv json "$docs/orders.csv"
if [ -n "$first" ]; then
  echo "pgo_train: the first failing run, $first — its output (last 40 lines):" >&2
  tail -n 40 "$LOG/first.err" >&2
fi
if [ "$ok" -eq 0 ]; then
  echo "pgo_train: FAIL — none of the $runs training runs exited 0 on $CX; the profile would be empty or partial" >&2
  exit 1
fi
echo "pgo_train: ${shards} conformance shards, the Benchmarks Game at small size, scripts/pgo/records.cx and eight document conversions run on $CX — $ok of $runs runs exited 0, $failed did not"
