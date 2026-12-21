#!/usr/bin/env bash
# bench/xap/serve_row.sh — the xap-serving row of the report card
# (cx-private#2128): the storefront page served over real HTTP by the cx arm
# (bench/xap/serve_storefront.cx under [$xap:serve]) against Go net/http +
# html/template serving the same page (serve_go/peer), one load generator
# (serve_go/load), arms alternating round by round, the order flipped each
# round. Each server runs for a fixed life under /usr/bin/time -l (its peak
# RSS) and ends on its own alarm; every arm is started the same way.
#
#   serve_row.sh ARM=BIN [ARM=BIN ...]
#
# BIN is an executable that serves the page on 127.0.0.1:$XS_PORT from
# $XS_RECORDS records: the native OUT, `cx-run` (a cx release binary, run as
# `cx --allow-env --allow-net serve_storefront.cx`), the Go peer. An arm named
# go-cache runs its BIN with XS_CACHE=1. The first arm's page is the
# reference: every other arm's page must be byte-equal to it (the answers
# check), or the run stops with rc 3.
#
# Env: ROUNDS (5) RECORDS (100) CONNS (64) WARM (3s) DUR (10s) LIFE (22)
#      LOAD (the load generator) LOAD_PROCS (4: GOMAXPROCS of the load
#      generator) OUT (a directory for the logs; default a temp dir)
# Prints one [serve-run arm= round= rps= p50-us= p99-us= peak-kb=] per run and
# one [serve-median arm= rps= p99-us= peak-kb=] per arm (the middle run).
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
ROUNDS="${ROUNDS:-5}" RECORDS="${RECORDS:-100}" CONNS="${CONNS:-64}"
WARM="${WARM:-3s}" DUR="${DUR:-10s}" LIFE="${LIFE:-22}" LOAD_PROCS="${LOAD_PROCS:-4}"
LOAD="${LOAD:?LOAD names the load generator (serve_go/load built)}"
OUT="${OUT:-$(mktemp -d /tmp/xap-serve-row.XXXXXX)}"; mkdir -p "$OUT"
PORT=28950
[ $# -ge 2 ] || { echo "usage: serve_row.sh ARM=BIN ARM=BIN ..." >&2; exit 2; }
ARMS=(); BINS=()
for a in "$@"; do ARMS+=("${a%%=*}"); BINS+=("${a#*=}"); done

wait_ready() { # $1 url; up to 10 s
  local i; for i in $(seq 1 100); do
    curl -s -o /dev/null "$1" 2>/dev/null && return 0
    perl -e 'select(undef,undef,undef,0.1)'; done; return 1; }

run_arm() { # $1 arm $2 bin $3 round
  local arm=$1 bin=$2 r=$3 cache= log="$OUT/$1.r$3"
  [ "$arm" = go-cache ] && cache=1
  local cmd=("$bin")
  [ "$arm" = cx-run ] && cmd=("$bin" --allow-env --allow-net "$HERE/serve_storefront.cx")
  # a listener left on the port would answer for this arm: stop instead
  if curl -s -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null; then
    echo "[serve-run arm=$arm round=$r error=\"port $PORT already answers before the arm starts\"]"; exit 4; fi
  XS_RECORDS=$RECORDS XS_PORT=$PORT XS_CACHE=$cache \
    /usr/bin/time -l perl -e 'alarm shift; exec @ARGV' "$LIFE" "${cmd[@]}" >"$log.srv" 2>"$log.time" &
  local tp=$!
  wait_ready "http://127.0.0.1:$PORT/" || { echo "[serve-run arm=$arm round=$r error=\"not ready in 10 s\"]"; wait $tp; return 1; }
  curl -s "http://127.0.0.1:$PORT/" >"$log.html"
  if [ ! -s "$OUT/ref.html" ]; then cp "$log.html" "$OUT/ref.html"
  elif ! cmp -s "$OUT/ref.html" "$log.html"; then
    echo "[serve-run arm=$arm round=$r error=\"page differs from the reference\"]"; wait $tp; exit 3; fi
  local bytes; bytes=$(wc -c <"$OUT/ref.html" | tr -d ' ')
  GOMAXPROCS=$LOAD_PROCS "$LOAD" -url "http://127.0.0.1:$PORT/" -c "$CONNS" -w "$WARM" -d "$DUR" -bytes "$bytes" >"$log.load" 2>&1
  local lrc=$?
  wait $tp
  local peak; peak=$(awk '/maximum resident set size/ {print int($1/1024)}' "$log.time")
  local l; l=$(cat "$log.load")
  local rps p50 p99
  rps=$(sed -n 's/.* rps=\([0-9.]*\).*/\1/p' <<<"$l"); p50=$(sed -n 's/.* p50-us=\([0-9]*\).*/\1/p' <<<"$l")
  p99=$(sed -n 's/.* p99-us=\([0-9]*\).*/\1/p' <<<"$l")
  echo "[serve-run arm=$arm round=$r rps=$rps p50-us=$p50 p99-us=$p99 peak-kb=$peak load-rc=$lrc bytes=$bytes $(sed -n 's/.*\(requests=[0-9]* errors=[0-9]*\).*/\1/p' <<<"$l")]"
  [ "$lrc" = 0 ] || return 1
  # the port is free again before the next arm binds it
  local i; for i in $(seq 1 50); do curl -s -o /dev/null "http://127.0.0.1:$PORT/" 2>/dev/null || break; perl -e 'select(undef,undef,undef,0.1)'; done
}

ROWS="$OUT/runs.txt"; : >"$ROWS"
n=${#ARMS[@]}
for r in $(seq 1 "$ROUNDS"); do
  for j in $(seq 0 $((n - 1))); do
    if [ $((r % 2)) = 1 ]; then k=$j; else k=$((n - 1 - j)); fi
    run_arm "${ARMS[$k]}" "${BINS[$k]}" "$r" | tee -a "$ROWS"
    s=${PIPESTATUS[0]}; [ "$s" -ge 3 ] && { echo "STOP rc=$s ($OUT)"; exit "$s"; }
  done
done

med() { sort -n | awk '{a[NR]=$1} END {print a[int((NR+1)/2)]}'; }
for a in "${ARMS[@]}"; do
  g() { grep "arm=$a " "$ROWS" | grep -v error= | sed -n "s/.* $1=\([0-9.]*\).*/\1/p" | med; }
  echo "[serve-median arm=$a runs=$(grep "arm=$a " "$ROWS" | grep -vc error=) rps=$(g rps) p50-us=$(g p50-us) p99-us=$(g p99-us) peak-kb=$(g peak-kb)]"
done | tee "$OUT/medians.txt"
echo "logs: $OUT"
