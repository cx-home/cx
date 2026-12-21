#!/usr/bin/env bash
# bench_game.sh — cx-private#1836 step 0: the ten Benchmarks Game programs at a
# fixed small size, run as the game runs them (bench/game/<p>.run.cx N). Each
# answer must match its recorded sha256 (a wrong answer fails like any case);
# each run's user CPU must stay under CEILING x its recorded baseline (default
# 3x, never under 0.5 s) — user CPU, not wall, so a loaded box does not
# fail it; a regression of the evaluator's step cost or a quadratic
# collection fails it. Prints the table; RECORD=1 rewrites bench/game/game.cxd.
#   usage: CX_BIN=path scripts/bench_game.sh
set -u
cd "$(dirname "$0")/../bench/game" || exit 2
CX="${CX_BIN:-cx}"
CEILING="${CEILING:-3}"
TABLE=game.cxd
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
fail=0
rows=()
printf '%-20s %8s %10s %10s %7s  %s\n' program n user-ms base-ms ratio answer
while read -r prog n sha base; do
  [ -z "$prog" ] && continue
  TIMEFORMAT='%U'
  { time "$CX" --allow-all "$prog.run.cx" "$n" > "$OUT/$prog.txt" 2> "$OUT/$prog.err"; } 2> "$OUT/$prog.time"
  t=$(tail -1 "$OUT/$prog.time")
  ums=$(awk -v t="${t:-0}" 'BEGIN { printf "%d", t * 1000 }')
  got=$( (shasum -a 256 "$OUT/$prog.txt" 2>/dev/null || sha256sum "$OUT/$prog.txt") | cut -c1-64)
  ans=ok
  if [ "$got" != "$sha" ]; then ans="WRONG (sha ${got:0:16})"; fail=1; fi
  ratio=$(awk -v u="$ums" -v b="$base" 'BEGIN { if (b > 0) printf "%.2f", u / b; else print "-" }')
  limit=$(awk -v b="$base" -v c="$CEILING" 'BEGIN { l = b * c; if (l < 500) l = 500; printf "%d", l }')
  if [ "$ums" -gt "$limit" ]; then ans="$ans; SLOW (>${limit} ms)"; fail=1; fi
  printf '%-20s %8s %10s %10s %7s  %s\n' "$prog" "$n" "$ums" "$base" "$ratio" "$ans"
  rows+=("  [program name=$prog n=$n sha256=$got user-ms=$ums]")
done < <(awk '/\[program name=/ { for (i = 1; i <= NF; i++) { split($i, kv, "="); gsub(/[\]\[]/, "", kv[2]); v[kv[1]] = kv[2] } print v["name"], v["n"], v["sha256"], v["user-ms"] }' "$TABLE")
if [ "${RECORD:-0}" = 1 ]; then
  { sed -n '1,/^\[game/p' "$TABLE"; printf '%s\n' "${rows[@]}"; echo ']'; } > "$OUT/new.cxd" && cp "$OUT/new.cxd" "$TABLE"
  echo "bench-game: recorded $TABLE"
  exit 0
fi
if [ "$fail" = 0 ]; then echo "bench-game OK — ten answers exact, each under ${CEILING}x its recorded user CPU"; else echo "bench-game: FAIL"; fi
exit "$fail"
