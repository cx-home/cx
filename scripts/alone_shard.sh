#!/bin/bash
# scripts/alone_shard.sh — cx tower round 42 (4) (flow-agent-r42 11-26, https://github.com/cx-home/cx-private/issues/2082):
# TRAIN 210's lock->push was 125 min; its alone list ran 66 min serially on box-2, fused_differential_test 25 of them
# (1206 s runtime, 17 s compile, 62 test_ functions in one process). This runs ONE alone test file as K processes, each
# compiled with V's -run-only <its test_ fns> and its own VTMP, in parallel. Same cases, same assertions:
#   plan <file> <k> [times]            -> 'SHARD <i> <load> <fn,fn,…>' — every 'fn test_*(' of the file in exactly one shard,
#                                         longest first to the lightest shard (LPT) over measured seconds ('<fn> <s>' lines;
#                                         an unmeasured fn weighs the max known, 1 with none)
#   run <file> <k> <logdir> [times]    -> V_CMD (the V binary + flags, e.g. 'third_party/v/v -cc cc -gc e …') -stats test
#                                         -run-only <fns> <file> per shard; rc 0 only when every shard is rc 0 AND every
#                                         planned fn printed an OK line in its shard's log ('OK [ i/n] <ms> ms <k> asserts | code.<fn>()'); writes <logdir>/times.txt
#                                         ('<fn> <seconds>') for the next plan; one 'ALONE-SHARD …' summary line
# Make target: test-vcx-alone-sharded ALONE_FILE=<file> ALONE_SHARDS=<k> ALONE_LOGDIR=<dir> (scripts/alone_shards.txt: the
# measured times). Plain bash (SHELL-PLAIN); no deletes outside <logdir>.
set -u
fns_of() { grep -E '^fn test_[A-Za-z0-9_]+\(' "$1" | sed -E 's/^fn (test_[A-Za-z0-9_]+)\(.*/\1/'; }
plan() {
  local file=$1 k=$2 times=${3:-}
  fns_of "$file" | awk -v k="$k" -v tf="$times" '
    BEGIN { if (tf != "") { while ((getline l < tf) > 0) { split(l, a, " "); if (a[1] !~ /^#/ && a[2] != "") t[a[1]] = a[2] + 0 } } }
    { n++; f[n] = $1; s[n] = (($1 in t) ? t[$1] : -1) }
    END {
      mx = 0; for (i = 1; i <= n; i++) if (s[i] > mx) mx = s[i]; if (mx == 0) mx = 1
      for (i = 1; i <= n; i++) { if (s[i] < 0) s[i] = mx; o[i] = i }
      for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (s[o[j]] > s[o[i]] || (s[o[j]] == s[o[i]] && o[j] < o[i])) { x = o[i]; o[i] = o[j]; o[j] = x }
      for (b = 1; b <= k; b++) { ld[b] = 0; ls[b] = "" }
      for (i = 1; i <= n; i++) { m = 1; for (b = 2; b <= k; b++) if (ld[b] < ld[m]) m = b; ld[m] += s[o[i]]; ls[m] = ls[m] (ls[m] == "" ? "" : ",") f[o[i]] }
      for (b = 1; b <= k; b++) if (ls[b] != "") printf "SHARD %d %g %s\n", b, ld[b], ls[b] }'
}
run() {
  local file=$1 k=$2 dir=$3 times=${4:-} name all got t0 rc=0 red="" seen=0 n i lst line
  name=$(basename "$file"); mkdir -p "$dir"
  plan "$file" "$k" "$times" > "$dir/plan.txt"
  all=$(fns_of "$file" | sort); got=$(cut -d' ' -f4 "$dir/plan.txt" | tr ',' '\n' | sort)
  n=$(printf '%s\n' "$all" | grep -c .)
  if [ "$all" != "$got" ]; then echo "ALONE-SHARD $name K=$k rc=2 COVERAGE: the plan does not hold every test_ fn once"; return 2; fi
  t0=$(date +%s)
  while read -r _ i _ lst; do
    ( mkdir -p "$dir/vtmp-$i"; export VTMP="$dir/vtmp-$i"
      $V_CMD -stats test -run-only "$lst" "$file" > "$dir/shard-$i.log" 2>&1; echo $? > "$dir/shard-$i.rc" ) &
  done < "$dir/plan.txt"
  wait
  : > "$dir/times.txt"; line=""
  while read -r _ i _ lst; do
    local r; r=$(cat "$dir/shard-$i.rc" 2>/dev/null || echo 99); [ "$r" = 0 ] || rc=1
    for f in ${lst//,/ }; do
      if grep -aqE "^\s*OK\s.*[^A-Za-z0-9_]$f(\(\))?\s*$" "$dir/shard-$i.log"; then
        seen=$((seen+1))
        grep -aE "^\s*OK\s.*[^A-Za-z0-9_]$f(\(\))?\s*$" "$dir/shard-$i.log" | tail -1 | awk -v f="$f" '{for(j=1;j<=NF;j++) if($(j+1)=="ms"){printf "%s %g\n", f, $j/1000; exit}}' >> "$dir/times.txt"
      else red="$red${red:+,}$f"; rc=1; fi
    done
    line="$line $i:rc$r"
  done < "$dir/plan.txt"
  echo "ALONE-SHARD $name K=$k rc=$rc wall=$(( $(date +%s) - t0 ))s shards:$line fns=$n seen=$seen${red:+ red=$red} (logs $dir; round 42 (4))"
  return $rc
}
case "${1:-}" in
  plan) plan "$2" "$3" "${4:-}";;
  run) run "$2" "$3" "$4" "${5:-}";;
  *) echo "usage: alone-shard.sh plan <file> <k> [times] | run <file> <k> <logdir> [times]"; exit 64;;
esac
