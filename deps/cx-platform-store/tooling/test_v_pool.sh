#!/bin/sh
# tooling/test_v_pool.sh — the main batch of `make test-v` (cx-platform-store#178), LONGEST FIRST.
#
#   sh tooling/test_v_pool.sh <jobs> <store-dir> <v> [v flags...]
#
# Runs every *_test.v file `v test vcx/cxstore/ vcx/store/ vcx/tests/` ran, one `v test <file>`
# each, <jobs> at a time. `v test` sorts its files by path and fills its pool in that order, so
# the long runners (tests/store_group_test.v: 14 s compile + 387 s run) started late and the batch
# waited for them alone: on the 12-08 box-p run's per-file times the sorted order ends at 974 s on
# 14 jobs where longest first ends at 649 s (the work / 14 is 648 s). tooling/test_v_long.txt names
# the long files, longest first; their RUNS start first, then every other file in path order (a
# long file shares a compile like any other: DESIGN-178 slice 5). The list
# only ORDERS: a file it names that is gone is skipped, a test it does not name still runs, so a
# stale list costs time, never a test.
#
# Output keeps `v test`'s shape: one OK / FAIL line per file (a failing file's whole log follows
# its line) and the closing `Summary for all V _test.v files: ...` line. Exit 1 when any file
# failed, 0 when all passed.
set -u
jobs=$1; sd=$2; shift 2
# No <jobs> given (no STORE_TV_JOBS, no VJOBS): the core count, AT MOST 8 (cx-platform-store#178).
# Many store tests start daemons and busy threads of their own, so one job is more than one core:
# the store's pre-merge row on box-2 (28 cores) ran 28 jobs and read 23,919 run job-s against
# box-p's 3,299 at 4 jobs for the same 490 files, with three timing tests red; at 8 jobs on the
# same box and load it read 7,876 run job-s and 0 red. A <jobs> the caller gives is used as given.
case "$jobs" in ''|*[!0-9]*|0) jobs=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 4)
  [ "$jobs" -gt 8 ] && jobs=8;; esac
# Beside other jobs, each run takes one GC mark worker and one walk worker, unless the caller set
# them (cx-platform-store#178): the collector's default is min(cores, 8) of each in every process,
# so 8 jobs ran 56+ markers on box-2's 28 cores. The live-flat 2037 file, 4 copies at once on box-1:
# 181 / 190 s a run at one worker against 238 / 222 s at the default (two rounds, order swapped).
if [ "$jobs" -gt 1 ]; then
  export VGC_MARK_WORKERS="${VGC_MARK_WORKERS:-1}" VGC_WALK_WORKERS="${VGC_WALK_WORKERS:-1}"
fi
t=$(mktemp -d "${TMPDIR:-/tmp}/store-test-v.XXXXXX") || exit 2
trap 'rm -rf "$t"' EXIT
# The files `v test <dir>` collects (cmd/tools/vtest.v should_test_dir): it WALKS each directory
# (a testdata directory and a symlinked directory are not entered) and takes *_test.v, *_test.c.v /
# *_test.<arch>.v / *_test.js.v (each graded or SKIPped by `v test <file>` exactly as in the walk) and
# *_test.vv2 — so a test added one level down still runs (design-store151o JUDGED 12-10).
( cd "$sd/vcx" && find cxstore store tests -name testdata -prune -o ! -type d \( -name '*_test.v' -o -name '*_test.*.v' -o -name '*_test.vv2' \) -print 2>/dev/null ) | LC_ALL=C sort > "$t/all"
: > "$t/order"
if [ -f "$sd/tooling/test_v_long.txt" ]; then
  sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' "$sd/tooling/test_v_long.txt" | grep -v '^$' | while read -r f; do
    grep -qxF "$f" "$t/all" && ! grep -qxF "$f" "$t/order" && echo "$f" >> "$t/order"
  done
fi
grep -vxF -f "$t/order" "$t/all" >> "$t/order"
n=$(wc -l < "$t/order" | tr -d ' ')
start=$(date +%s)
mkdir "$t/logs" "$t/shadow"
# THE ITEMS (DESIGN-178 slice 5): tooling/test_v_batch.py's batches of EVERY file, the long ones
# included (one program a batch, a process a member), then every file it left alone, in path order.
# The long list orders the RUN phase only (below): since the build and the run are two phases a
# long file needs no program of its own to start first, and a 45-file batch compiles in the time
# of one file (box-p 12-13, r178s4: 40 one-file programs were 957 of 1,132 compile job-s).
# No python3, or STORE_TV_BATCH=0: no batches, one program a file.
if [ "${STORE_TV_BATCH:-1}" != 0 ] && command -v python3 > /dev/null 2>&1; then
  python3 -I "$sd/tooling/test_v_batch.py" "$sd" "$t/shadow" "${STORE_TV_BATCH_MAX:-48}" $(cat "$t/order") > "$t/plan" || cp "$t/order" "$t/plan"
  awk 'NF > 1' "$t/plan" > "$t/items"; awk 'NF == 1' "$t/plan" | sort >> "$t/items"
else
  cp "$t/order" "$t/items"
fi
items=$(wc -l < "$t/items" | tr -d ' ')
# TWO PHASES (DESIGN-178 slices 0 + 1, https://github.com/cx-home/cx-platform-store/issues/178#issuecomment-7670791799).
# (1) BUILD: each item is one program, built once (`v -skip-running -o`, what `v test` runs
#     before it starts a file): a file alone, or a batch of tooling/test_v_batch.py. A file with a
#     `// vtest` line, or not named *_test.v, keeps its own `v test` (its flags / constraints).
# (2) RUN: one process a file — the file alone runs its program; a batch member runs the batch's
#     program with STORE_TV_MEMBER=<file>, so it has its own heap, globals, clock, environment and
#     exit, as alone. The long files' runs start first. A batch that does not build, or a member
#     that is red in its batch, runs alone with `v test`, and THAT answer stands.
# Every file's line carries its program's compile (C:) and its own run (R:) in ms; the summary
# adds the compile and run job-seconds. (The v command and its flags ride T_V, split on blanks.)
mkdir "$t/bin" "$t/c"
export T_DIR="$t" T_SD="$sd" T_V="$*"
tr '\n' '\0' < "$t/items" | xargs -0 -n 1 -P "$jobs" sh -c '
  ms() { perl -MTime::HiRes=time -e "printf q(%d), time*1000"; }
  set -- $1
  if [ $# = 1 ]; then src="$T_SD/vcx/$1"; else src=$1; fi
  k=$(echo "$1" | tr / _ | sed -e "s/\.v\$//" -e "s/[^A-Za-z0-9_-]/_/g")
  case "$1" in
    *_test.v) if [ $# = 1 ] && grep -q "^// vtest" "$src"; then echo "vtest 0" > "$T_DIR/c/$k"; exit 0; fi ;;
    *) echo "vtest 0" > "$T_DIR/c/$k"; exit 0 ;;
  esac
  c0=$(ms); VJOBS=1 $T_V -skip-running -o "$T_DIR/bin/$k" "$src" > "$T_DIR/logs/C-$k.log" 2>&1; rc=$?; c1=$(ms)
  echo "$rc $((c1 - c0))" > "$T_DIR/c/$k"' store-test-v-build
# CX-DEV FIRST (DESIGN-178 slice 4): under `make test-v` cx-dev builds beside the build phase above
# (tooling/test_v.mk); the tests exec it, so no test runs before its status (STORE_TV_DEVRC) reads 0.
# A chain that ends without a status (STORE_TV_CHAIN gone) is a red, never a wait forever.
if [ -n "${STORE_TV_DEVRC:-}" ]; then
  w0=$(date +%s)
  while [ ! -s "$STORE_TV_DEVRC" ]; do
    if [ -n "${STORE_TV_CHAIN:-}" ] && ! kill -0 "$STORE_TV_CHAIN" 2> /dev/null && [ ! -s "$STORE_TV_DEVRC" ]; then break; fi
    sleep 1
  done
  devrc=$(cat "$STORE_TV_DEVRC" 2> /dev/null); devrc=${devrc:-none}
  echo "store test-v: build phase done; cx-dev status $devrc after $(( $(date +%s) - w0 )) s more"
  if [ "$devrc" != 0 ]; then
    echo "Summary for all V _test.v files: $n failed, 0 passed, $n total. cx-dev did not build (status $devrc): no test ran."
    exit 1
  fi
fi
# the run list, one line a file: <mode> <program key> <compile ms> <file>; modes: A alone, M member, V v test
: > "$t/runs"
while read -r line; do
  set -- $line
  k=$(echo "$1" | tr / _ | sed -e "s/\.v\$//" -e "s/[^A-Za-z0-9_-]/_/g")
  read -r crc cms < "$t/c/$k" 2>/dev/null || { crc=1; cms=0; }
  if [ $# = 1 ]; then
    if [ "$crc" = 0 ]; then echo "A $k $cms $1" >> "$t/runs"; else echo "V - 0 $1" >> "$t/runs"; fi
  else
    b=$1; shift; bk=$(basename "$b" .v)
    if [ "$crc" = 0 ]; then first=$cms; for f in "$@"; do echo "M $k $first $f" >> "$t/runs"; first=0; done
    else
      { echo "$bk does not build: its $# files run one by one ($*); the build said:"
        grep -a -m6 -E "error:" "$t/logs/C-$k.log" | sed "s/^/    /"; } >> "$t/batch-red"
      for f in "$@"; do echo "V - 0 $f" >> "$t/runs"; done
    fi
  fi
done < "$t/items"
# the long files' runs first (they lead the order), then the rest in their items' order
nlong=$(head -n "$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' "$sd/tooling/test_v_long.txt" 2>/dev/null | grep -v '^$' | grep -cxF -f - "$t/all")" "$t/order" | wc -l | tr -d ' ')
head -n "$nlong" "$t/order" | while read -r f; do grep -m1 " $f\$" "$t/runs"; done > "$t/runs2"
grep -vxF -f "$t/runs2" "$t/runs" >> "$t/runs2"
tr '\n' '\0' < "$t/runs2" | xargs -0 -n 1 -P "$jobs" sh -c '
  ms() { perl -MTime::HiRes=time -e "printf q(%d), time*1000"; }
  set -- $1; mode=$1; pk=$2; cms=$3; f=$4
  k=$(echo "$f" | tr / _); L="$T_DIR/logs/$k.log"
  alone() { VJOBS=1 $T_V test "$T_SD/vcx/$f" > "$L" 2>&1; echo "$? $f" >> "$T_DIR/rc"; }
  if [ "$mode" = V ]; then alone; exit 0; fi
  r0=$(ms)
  if [ "$mode" = M ]; then STORE_TV_MEMBER=$f VJOBS=1 "$T_DIR/bin/$pk" > "$L.run" 2>&1; rc=$?
  else VJOBS=1 "$T_DIR/bin/$pk" > "$L.run" 2>&1; rc=$?; fi
  r1=$(ms)
  tag=alone; [ "$mode" = M ] && tag=$(echo "$pk" | sed "s/.*_\(batch_[0-9]*\)_test\$/\1/")
  if [ $rc = 0 ]; then
    { echo "OK    [$tag] C: $cms ms, R: $((r1 - r0)) ms $T_SD/vcx/$f"; cat "$L.run"; } > "$L"; echo "0 $f" >> "$T_DIR/rc"
    echo "$cms $((r1 - r0))" >> "$T_DIR/cr"
  elif [ "$mode" = M ]; then
    { echo "$tag: $f red in its batch (rc $rc), runs alone; the batch run said:"
      grep -a -m6 -E "error:|^ *FAIL|> assert|Message" "$L.run" | sed "s/^/    /"; } >> "$T_DIR/batch-red"
    echo "$cms $((r1 - r0))" >> "$T_DIR/cr"
    alone
  else
    { echo "FAIL  [$tag] C: $cms ms, R: $((r1 - r0)) ms $T_SD/vcx/$f"; cat "$L.run"; } > "$L"; echo "$rc $f" >> "$T_DIR/rc"
    echo "$cms $((r1 - r0))" >> "$T_DIR/cr"
  fi' store-test-v-run
fail=0; pass=0
while read -r f; do
  k=$(echo "$f" | tr / _); rc=$(grep -m1 " $f\$" "$t/rc" 2>/dev/null | cut -d' ' -f1)
  line=$(grep -a -m1 -E '^[[:space:]]*(OK|FAIL|SKIP)[[:space:]]' "$t/logs/$k.log" 2>/dev/null)
  if [ "${rc:-1}" = 0 ]; then
    pass=$((pass + 1)); echo "${line:-OK    $sd/vcx/$f}"
  else
    fail=$((fail + 1)); echo "${line:-FAIL  $sd/vcx/$f}"; cat "$t/logs/$k.log"
  fi
done < "$t/order"
[ -f "$t/batch-red" ] && cat "$t/batch-red"
cjs=$(awk '{c += $2} END {printf "%d", c / 1000}' "$t"/c/* 2>/dev/null); rjs=$(awk '{r += $2} END {printf "%d", r / 1000}' "$t/cr" 2>/dev/null)
nv=$(grep -c '^V ' "$t/runs2" 2>/dev/null); nbuilt=$(grep -L '^vtest' "$t"/c/* 2>/dev/null | wc -l | tr -d ' ')
echo "Summary for all V _test.v files: $fail failed, $pass passed, $n total. Elapsed time: $(( ($(date +%s) - start) * 1000 )) ms, on $jobs parallel jobs (longest first, tooling/test_v_long.txt; $items programs for $n files, $(grep -c . "$t/plan" 2>/dev/null || echo 0) plan lines; $nbuilt built once, ${nv:-0} by v test; compile ${cjs:-0} job-s, run ${rjs:-0} job-s)."
[ "$fail" = 0 ]
