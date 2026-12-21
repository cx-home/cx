#!/bin/bash
# scripts/gate_alone.sh — cx tower round 43 (2) (flow-agent-r43 11-26, https://github.com/cx-home/cx-private/issues/2086):
# a train's ALONE list (sel.env SEL_ALONE) in one pass, for the merge chain in place of its serial 'for f' loop.
# WHY (merge-212 11:37 ET 11-26): TRAIN 211's alone list ran ~66 min serially on box-2 — fused_differential_test 1202 s in one
# process, and each native_tcc_* file ~6 min for a 2-12 s test because every 'make test-vcx-suite' re-links target/cx-dev.
# Same files, same assertions, three changes:
#   - a file named '# SHARD-FILE <basename>' in scripts/alone_shards.txt runs as test-vcx-alone-sharded (scripts/alone_shard.sh:
#     GATE_ALONE_SHARDS processes, default 4, every test_ fn exactly once, green only when every fn printed OK; LPT on the
#     measured seconds in the same file);
#   - native_tcc_* files run in ONE make under env -u CX_NATIVE_TCC with VJOBS=1 (one at a time, the tier on, as merge-212's
#     train212 chain does);
#   - when target/cx-dev exists (the gate's suite built it on this tree) every make gets -o build-vcx-dev -o build-vcx-kit:
#     one dev build per gate, not one per file (GATE_ALONE_BUILD=1: build anyway).
# Every other file runs alone as before (vcx/code -> test-vcx-code, else test-vcx-suite). Groups run one after another (each
# alone on the box); every group runs when one is red.
#   plan <file>…          -> 'GROUP <kind> <name> <command>' per group
#   run <logdir> <file>…  -> <logdir>/gate-alone-<name>.log per group, <logdir>/gate-alone.status lines
#                            'GATE-ALONE group <kind> <name> rc=<rc> sec=<s>' and 'GATE-ALONE DONE rc=<0|1> groups=<n> red=<names|none> sec=<s>';
#                            rc 1 when any group is red. Run from the train worktree's root. Plain bash (SHELL-PLAIN).
set -u
SHARDS_FILE=scripts/alone_shards.txt
K=${GATE_ALONE_SHARDS:-4}
shard_p() { [ -f "$SHARDS_FILE" ] && grep -qE "^# SHARD-FILE $(basename "$1")( |$)" "$SHARDS_FILE"; }
groups() {
  local f b tcc=""
  for f in "$@"; do b=$(basename "$f" .v)
    if shard_p "$f"; then echo "GROUP shard $b make test-vcx-alone-sharded ALONE_FILE=$f ALONE_SHARDS=$K"; fi
  done
  for f in "$@"; do b=$(basename "$f" .v); case $b in native_tcc_*) shard_p "$f" || tcc="$tcc $f";; esac; done
  [ -n "$tcc" ] && echo "GROUP tcc native_tcc env -u CX_NATIVE_TCC VJOBS=1 make test-vcx-suite SUITE_FILES=${tcc# }"
  for f in "$@"; do b=$(basename "$f" .v)
    shard_p "$f" && continue
    case $b in native_tcc_*) continue;; esac
    case $f in */vcx/code/*) echo "GROUP alone $b make test-vcx-code CODE_TEST_DIRS=$f";; *) echo "GROUP alone $b make test-vcx-suite SUITE_FILES=$f";; esac
  done
}
run() {
  local dir=$1; shift
  local o="" t0 t1 rc all=0 red="" n=0 kind name rest log
  mkdir -p "$dir"; : > "$dir/gate-alone.status"
  if [ -f deps/cx-core-code/vcx/target/cx-dev ] && [ "${GATE_ALONE_BUILD:-0}" != 1 ]; then o="-o build-vcx-dev -o build-vcx-kit"; fi
  t0=$(date +%s)
  while read -r _ kind name rest; do
    [ -n "$kind" ] || continue
    n=$((n+1)); log="$dir/gate-alone-$name.log"; t1=$(date +%s)
    case $kind in
      shard) mk=${rest#make }; make $o $mk ALONE_LOGDIR="$dir/shards-$name" > "$log" 2>&1; rc=$?;;
      tcc) fl=${rest#*SUITE_FILES=}; env -u CX_NATIVE_TCC VJOBS=1 make $o test-vcx-suite SUITE_FILES="$fl" > "$log" 2>&1; rc=$?;;
      *) mk=${rest#make }; make $o $mk > "$log" 2>&1; rc=$?;;
    esac
    echo "GATE-ALONE group $kind $name rc=$rc sec=$(( $(date +%s) - t1 )) $(grep -a -E '^ALONE-SHARD |^Summary for all' "$log" | tail -1 | cut -c1-160)" >> "$dir/gate-alone.status"
    [ $rc = 0 ] || { all=1; red="$red${red:+,}$name"; }
  done <<EOF
$(groups "$@")
EOF
  echo "GATE-ALONE DONE rc=$all groups=$n red=${red:-none} sec=$(( $(date +%s) - t0 )) (round 43 (2))" >> "$dir/gate-alone.status"
  cat "$dir/gate-alone.status"
  return $all
}
case "${1:-}" in
  plan) shift; groups "$@";;
  run) shift; d=${1:?logdir}; shift; run "$d" "$@";;
  *) echo "usage: gate_alone.sh plan <file>… | run <logdir> <file>…"; exit 64;;
esac
