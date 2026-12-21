#!/usr/bin/env bash
# bench/flow — the cx-platform/flow performance and scale step (§9 of
# spec/03-approved/platform/flow.md, RULED WF-14; #1265 W1 packet C).
#
# Floors are SET FROM THE FIRST MEASUREMENT and ratcheted like bench/repr:
# ledger/bench_flow_first_measurement_2026_09_04.md records the numbers, the
# machine and the binary they came off, and this file carries the floors they
# set. A wave that makes a row worse reds this step; a wave that improves one
# RE-PINS the floor in the same commit. A floor is never loosened without a
# ruling.
#
# TWO HALVES, ON PURPOSE.
#
#   COUNTS — transitions per map item, bytes per map item, one effect per step.
#   Machine-independent: the same numbers on a loaded machine and on other
#   hardware, because they are counts of what the journal holds. These are the
#   rows §4.12 makes a claim about, so they are asserted TIGHT.
#
#   TIMES — transitions/s, latencies, the map's wall time. Machine-dependent,
#   and the reason this step is NOT in TEST_TARGETS: `make test` runs under
#   `-j`, and a wall-clock floor there fails on a busy machine rather than on a
#   regression (the bench/repr README's argument, applied honestly in the other
#   direction — repr's quantity is a RATIO, ours is a duration). They are
#   asserted here with 3x headroom over the first measurement, which catches an
#   order-of-magnitude regression and tolerates an ordinary loaded laptop.
#
# Usage:
#   bench/flow/run.sh          # or: make bench-flow
#   CX_FLOW_BENCH_QUIET=1 bench/flow/run.sh    # numbers only, no prose
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
HERE="$REPO/bench/flow"
# CX_BIN overrides; otherwise the DEV artifact its `make bench-flow`
# prerequisite builds (#1312 gave the dev CLI its own path), falling back to
# the shipped one. Before the split both names were the same file, so this
# harness measured whichever build wrote target/cx last.
CX="${CX_BIN:-$REPO/vcx/target/cx-dev}"
[[ -x "$CX" ]] || CX="$REPO/vcx/target/cx"

if [[ ! -x "$CX" ]]; then
  echo "bench/flow: FAIL — no cx binary at $CX." >&2
  echo "bench/flow: build it first: devbox run -- make build-vcx-dev" >&2
  exit 2
fi

# ── the ratchet ─────────────────────────────────────────────────────────────
#
# FIRST MEASUREMENT 2026-09-04, darwin-arm64 (M-series, 10 cores), dev build
# (`make build-vcx-dev`, -gc e), mem store. Ledger:
# ledger/bench_flow_first_measurement_2026_09_04.md.
#
# RE-PINNED 2026-09-06 by W1-E, the snapshot-anchored reader (RULED:
# 1265-PC-2), and again the same day by the adaptive default interval (RULED:
# 1265-PE-1). Ledger: ledger/bench_flow_w1e_anchored_reader_2026_09_06.md.
# An improvement re-pins in the same commit, so every row a faster reader
# moved is tightened here — the ratchet is not left slack for a later
# regression to hide in.
#
#   row                          W1 (09-04)  W1-E(64)  PE-1(rule)  pinned here
#   transitions/s, ONE stream       14/s       24/s       27/s       >= 8/s
#   transitions/s, 1 stream        146/s      160/s      140/s       >= 53/s
#   transitions/s, 8 streams       133/s      176/s      167/s       >= 58/s
#   transitions/s, 64 streams      124/s      169/s      160/s       >= 56/s
#   start -> first effect         44.2 ms    50.1 ms    10.4 ms      <= 150 ms
#   advance latency, length 10    27.6 ms    24.0 ms     8.7 ms      <=  90 ms
#   advance latency, length 1e3 1446   ms    10.4 ms     9.2 ms      <=  30 ms
#   advance latency, length 1e4      n/m     10.8 ms    14.1 ms      <=  45 ms
#   advance FLATNESS, 1e4 / 1e3      n/m      1.04x      1.53x       <=   4x
#   map of 40 items, mp 10        7.88 s     3.43 s     2.44 s       <=   8 s
#   map of 200 items                 n/m    36.0  s    19.3  s       <=  60 s
#   map of 1 000 items (opt-in)      n/m   574    s       n/m        <= 1800 s
#   map parent transitions/item        2          2          2       <= 2   (COUNT)
#   map parent bytes per item        918        920        920       <= 1100 (COUNT)
#
# WHICH ROWS PE-1 RE-PINNED, AND WHICH IT LEFT. The two map wall rows are the
# ones the interval OWNS — they are the both-halves quantity the PE-1 sweep
# measured, they moved 1.4x and 1.9x in the direction the sweep predicts, and
# they are tightened to roughly 3x here. `advance latency, length 1e3` is the
# same story on the read side (the rule gives 32 at that head, not 64) and is
# tightened with it. The throughput rows and `start -> first effect` are NOT
# re-pinned: three of the four moved DOWN and start moved 5x, on runs far too
# short to reach any interval — that is machine variance, and tightening a
# floor onto noise buys a false red, not a ratchet.
#
# THE FLATNESS ROW IS W1-E'S EXIT (§9, and PC-2's own words: "its exit gate is
# exactly §9's flat-latency row"), and PE-1 changed what it measures — say so
# plainly. Before the anchored reader an `advance` was LINEAR in run length:
# 27.6 ms at 10 transitions against 1 446 ms at 1 000. With a FIXED interval
# the steady-state read became O(1) and the ratio was 1.04x — but only because
# this row measures a PARKED advance, which is the read half alone; the write
# half a fixed interval still owes is O(length/interval) and grows with the
# stream, and no row here ever saw it. With the square-root rule the read half
# is O(sqrt(length)) — 1.53x across a 10x length change, against sqrt(10)=3.2
# for a pure square root — and the write half is O(sqrt(length)) too, which is
# the trade the map rows measure and reward. So the ceiling stays 4x, which
# the rule fits with room, and this row is now a bound on the SUM being
# sub-linear rather than a claim that the read is flat. The COLD rows are
# printed and never gated — they are what the first reader of an un-anchored
# history pays, once, and they are honest to report and useless to ratchet.
#
# The 1 000-item map row is NOT re-pinned: it is opt-in (CX_FLOW_BENCH_LONG=1)
# and PE-1 did not re-run it, so its ceiling still describes the 64 run. An
# unmeasured row is not tightened.
#
# The two COUNT rows are the §4.12 claim: what the parent stream carries per
# child is a fixed-size row, never the child's own steps, results or effects.
# 2 transitions per item is the measured truth of §4.12's "thereafter only
# count transitions" — one claim (cursor/started) and one completion
# (done/failed) — and it is NOT O(1) per map; the wave reports that sentence
# rather than editing the spec (see the ledger). They are now checked at EVERY
# map size the step runs, which is what makes "constant across N" an assertion
# rather than a single point. A snapshot anchor is NOT a per-item cost, so it
# is counted and reported on its own row and never folded into bytes-per-item.
#
# The racing-advancer row of §9/§11 is NOT here: it needs real processes and
# lives in real/racing_advancers.cx, which asserts exactly one journaled
# effect per step across eight `cx` processes over a file:// journal. That program
# runs in `make real` (in `make check`) — the count is load-insensitive.
FLOOR_ONE_STREAM_PER_S=8
FLOOR_N1_PER_S=53
FLOOR_N8_PER_S=58
FLOOR_N64_PER_S=56
# §9 row 3 / #1317 step 2 — the SERVED-STORE parallel-writer row. UNPINNED
# until its first measurement: the step's own rule is that floors come from a
# measurement, and a number invented here would be a floor nothing measured.
# The opt-in row prints the numbers and says they are unpinned; pinning them
# and writing the ledger entry is one commit.
FLOOR_SERVED_N1_PER_S=unpinned
FLOOR_SERVED_N8_PER_S=unpinned
FLOOR_SERVED_N64_PER_S=unpinned
CEIL_START_MS=150
CEIL_ADV10_MS=90
CEIL_ADV1000_MS=30
CEIL_ADV10000_MS=45
CEIL_ADV_FLATNESS=4
CEIL_MAP40_MS=8000
CEIL_MAP200_MS=60000
CEIL_MAP1000_MS=1800000
CEIL_MAP_TRANSITIONS_PER_ITEM=2
CEIL_MAP_BYTES_PER_ITEM=1100

fail=0
say() { [[ "${CX_FLOW_BENCH_QUIET:-0}" == "1" ]] || echo "$*"; }

# field VALUE out-of-one-row: reads `name=value` out of a rendered row.
field() { sed -n "s/.*[[ ]$2=\\('\\)\\{0,1\\}\\([^]' ]*\\).*/\\2/p" <<< "$1" | head -1; }

# rows OUTPUT name: every rendered `[row name=NAME …]` of that name, one per line.
rows() { tr ']' '\n' <<< "$1" | grep -F "name=$2" || true; }

check_ge() { # label value floor unit
  local ok
  ok="$(awk -v v="$2" -v f="$3" 'BEGIN{print (v+0 >= f+0) ? 1 : 0}')"
  if [[ "$ok" == "1" ]]; then
    printf '  %-46s %12s %-6s  >= %-8s PASS\n' "$1" "$2" "$4" "$3"
  else
    printf '  %-46s %12s %-6s  >= %-8s FAIL\n' "$1" "$2" "$4" "$3"
    echo "bench/flow: FAIL — $1 fell to $2 $4, under the pinned floor $3 (§9 ratchet)." >&2
    fail=1
  fi
}

check_le() { # label value ceiling unit
  local ok
  ok="$(awk -v v="$2" -v c="$3" 'BEGIN{print (v+0 <= c+0) ? 1 : 0}')"
  if [[ "$ok" == "1" ]]; then
    printf '  %-46s %12s %-6s  <= %-8s PASS\n' "$1" "$2" "$4" "$3"
  else
    printf '  %-46s %12s %-6s  <= %-8s FAIL\n' "$1" "$2" "$4" "$3"
    echo "bench/flow: FAIL — $1 rose to $2 $4, over the pinned ceiling $3 (§9 ratchet)." >&2
    fail=1
  fi
}

ms_of_ns() { awk -v n="$1" 'BEGIN{printf "%.1f", n/1000000}'; }

say "bench/flow — cx-platform/flow §9 rows (mem store, $(uname -s)-$(uname -m))"
say "  binary: $CX"
say ""

# ── throughput: transitions/s on one stream, and across N streams ───────────
say "throughput (§9 rows 1-2)"
out="$("$CX" --allow-all "$HERE/throughput.cx")"
one="$(rows "$out" transitions-per-s-one-stream)"
[[ -n "$one" ]] || { echo "bench/flow: FAIL — throughput.cx produced no one-stream row: $out" >&2; exit 1; }
check_ge "transitions/s, ONE stream ($(field "$one" transitions) transitions)" \
  "$(field "$one" per-s)" "$FLOOR_ONE_STREAM_PER_S" "tr/s"

while IFS= read -r row; do
  [[ -n "$row" ]] || continue
  n="$(field "$row" streams)"
  ps="$(field "$row" per-s)"
  case "$n" in
    1)  check_ge "transitions/s, 1 stream x 4-step runs"  "$ps" "$FLOOR_N1_PER_S"  "tr/s" ;;
    8)  check_ge "transitions/s, 8 streams x 4-step runs" "$ps" "$FLOOR_N8_PER_S"  "tr/s" ;;
    64) check_ge "transitions/s, 64 streams x 4-step runs" "$ps" "$FLOOR_N64_PER_S" "tr/s" ;;
  esac
done <<< "$(rows "$out" transitions-per-s-n-streams)"

# ── latency: start -> first effect, advance at 10 / 1 000 / 10 000 ──────────
#
# Two rows per length since W1-E: `cold-advance-latency` is the FIRST read of
# an un-anchored history (the genesis fold, printed and never gated) and
# `advance-latency` is the steady state that follows it (gated, and the row
# §9's flat-latency claim is about).
say ""
say "latency (§9 rows 3-4)"
out="$("$CX" --allow-all "$HERE/latency.cx")"
st="$(rows "$out" start-to-first-effect)"
[[ -n "$st" ]] || { echo "bench/flow: FAIL — latency.cx produced no start row: $out" >&2; exit 1; }
check_le "start -> first effect (one-step run)" "$(ms_of_ns "$(field "$st" ns)")" "$CEIL_START_MS" "ms"
while IFS= read -r row; do
  [[ -n "$row" ]] || continue
  say "  cold (genesis fold, ungated), run length $(field "$row" run-length): $(ms_of_ns "$(field "$row" ns)") ms"
done <<< "$(rows "$out" cold-advance-latency)"
adv1000_ms=""
adv10000_ms=""
while IFS= read -r row; do
  [[ -n "$row" ]] || continue
  len="$(field "$row" run-length)"
  ms="$(ms_of_ns "$(field "$row" ns)")"
  case "$len" in
    10)     check_le "advance latency, run length 10"     "$ms" "$CEIL_ADV10_MS"    "ms" ;;
    1000)   adv1000_ms="$ms";  check_le "advance latency, run length 1000"   "$ms" "$CEIL_ADV1000_MS"   "ms" ;;
    10000)  adv10000_ms="$ms"; check_le "advance latency, run length 10000"  "$ms" "$CEIL_ADV10000_MS"  "ms" ;;
    100000) say "  advance latency, run length 100000 (CX_FLOW_BENCH_LONG): $ms ms" ;;
  esac
done <<< "$(rows "$out" advance-latency)"

# W1-E's EXIT: the advance is FLAT in run length. A ratio, so it is the one
# time-shaped row this step can assert tightly on a loaded machine.
if [[ -n "$adv1000_ms" && -n "$adv10000_ms" ]]; then
  ratio="$(awk -v a="$adv10000_ms" -v b="$adv1000_ms" 'BEGIN{printf "%.2f", (b+0>0)? a/b : 999}')"
  check_le "advance FLATNESS, 10 000 / 1 000 (W1-E exit)" "$ratio" "$CEIL_ADV_FLATNESS" "x"
else
  echo "bench/flow: FAIL — latency.cx produced no 1 000 / 10 000 advance rows to compare." >&2
  fail=1
fi

# ── map: wall time, and what the PARENT stream carries per item ─────────────
#
# Every size the step ran is checked, not just the first: "constant per item
# across N" is an assertion over the SET of sizes. 1 000 items is opt-in
# (CX_FLOW_BENCH_LONG=1) — it is ten minutes of wall clock.
say ""
say "map fan-out (§9 row 5)"
out="$("$CX" --allow-all "$HERE/map.cx")"
wall="$(rows "$out" map-wall-time)"
par="$(rows "$out" map-parent-stream)"
[[ -n "$wall" && -n "$par" ]] || { echo "bench/flow: FAIL — map.cx produced no rows: $out" >&2; exit 1; }
while IFS= read -r row; do
  [[ -n "$row" ]] || continue
  items="$(field "$row" items)"
  status="$(field "$row" status)"
  if [[ "$status" != ":done" ]]; then
    echo "bench/flow: FAIL — the $items-item map run ended $status, not :done: $row" >&2
    fail=1
  fi
  ms="$(ms_of_ns "$(field "$row" ns)")"
  case "$items" in
    40)   check_le "map of 40 items, max-parallel 10 (wall)"    "$ms" "$CEIL_MAP40_MS"   "ms" ;;
    200)  check_le "map of 200 items, max-parallel 10 (wall)"   "$ms" "$CEIL_MAP200_MS"  "ms" ;;
    1000) check_le "map of 1000 items, max-parallel 10 (wall)"  "$ms" "$CEIL_MAP1000_MS" "ms" ;;
  esac
done <<< "$wall"
while IFS= read -r row; do
  [[ -n "$row" ]] || continue
  items="$(field "$row" items)"
  check_le "map parent transitions per item, N=$items (COUNT)" "$(field "$row" transitions-per-item)" \
    "$CEIL_MAP_TRANSITIONS_PER_ITEM" "tr"
  check_le "map parent bytes per item, N=$items (COUNT)" "$(field "$row" bytes-per-item)" \
    "$CEIL_MAP_BYTES_PER_ITEM" "B"
  say "  N=$items parent stream: $(field "$row" transitions) transitions in $(field "$row" entries) entries, $(field "$row" bytes) bytes, plus $(field "$row" anchors) anchors ($(field "$row" anchor-bytes) B)"
done <<< "$par"

# ── §9 row 3 / #1317 step 2: THE PARALLEL-WRITER ROW OVER A SERVED STORE ────
#
# The claim the whole scale-out shape rests on is that the PER-STREAM COMMIT
# LOCK IS THE ONLY SERIALIZATION POINT. Nothing tested it: the first
# measurement says so in as many words — "64 SIMULTANEOUS writers never run
# (needs the served store)" — and the N-stream rows above are N streams driven
# by ONE process over a mem:// store, which cannot see a server-side lock at
# all.
#
# So: one real `cx store-serve` daemon, and N writers AS SEPARATE PROCESSES
# over `cx-store://`, each owning its own stream. Sequential-equivalent work is
# the 1-writer row measured through the same daemon, so the ratio is the
# measurement and the absolute numbers are the machine's.
#
# OPT-IN, and honestly labelled: this row spawns processes and binds a port, so
# it is not part of the default step a developer runs — CX_FLOW_BENCH_SERVED=1.
# Opt-in is not unmeasured; the ledger carries the number and the floor.
if [[ "${CX_FLOW_BENCH_SERVED:-0}" == "1" ]]; then
  say ""
  say "── served store, N simultaneous writer PROCESSES (§9 row 3) ──"
  # TWO ports and TWO principals, because the served store's PRODUCTION shape
  # is the only one worth measuring (all four measured against the daemon,
  # 2026-09-08, before this step ever held the build slot):
  #
  #   1. the daemon opens a `file://` mount, so it needs `--allow-read
  #      --allow-write` — a `--allow-net`-only daemon refuses to boot with
  #      CXER0271 and the step would report "never bound the port".
  #   2. the grants are per-PATH-unscoped by design: `--allow-read=DIR` is
  #      REFUSED loudly (read scoping is not implemented, #1059/#1061), so the
  #      bare grant is the accepted spelling.
  #   3. `cx-store://` is the TLS scheme and dials `tls://`; with no `[tls]`
  #      section the handshake fails (CXER4512). The cleartext DEV scheme is
  #      `cx-store+xsp://`, and its address is the `[xsp]` listener's — which
  #      the config requires to DIFFER from `[bind]`. Hence two ports.
  #   4. the XSP listener's default posture is MUTUAL (`[xsp [policy]]` mode
  #      `mutual`), so an anonymous initiator is refused
  #      (XSP-AUTH-ANONYMOUS-REFUSED, §4.7). The writers therefore carry a
  #      minted client identity and the daemon carries its grant. That is the
  #      posture an adopter runs, and measuring the open posture instead would
  #      report a number no deployment can reproduce.
  #
  # The handshake is OUTSIDE each writer's measured window (`served.cx` starts
  # its clock after `open`/`attach`), and inside the step's wall clock — which
  # is why both rows are printed below.
  sv_p1=""; sv_p2=""
  for _try in 1 2 3 4 5 6 7 8; do
    cand=$(( 18000 + RANDOM % 20000 ))
    if ! nc -z 127.0.0.1 "$cand" 2>/dev/null; then
      if [[ -z "$sv_p1" ]]; then sv_p1="$cand"
      elif [[ "$cand" != "$sv_p1" ]]; then sv_p2="$cand"; break
      fi
    fi
  done
  if [[ -z "$sv_p1" || -z "$sv_p2" ]]; then
    echo "bench/flow: FAIL — could not allocate two ports for cx store-serve (the store wire + XSP)" >&2
    fail=1
  else
    sv_dir="$(mktemp -d "${TMPDIR:-/tmp}/cx-bench-served.XXXXXX")"
    sv_cfg="$sv_dir/store-serve.cx"
    sv_log="$sv_dir/daemon.log"
    # the two principals, minted OFFLINE by the shipped tool — never a
    # hand-written DID, and never a seed committed to the tree.
    "$CX" store-mint-principal --id bench-store  --seed-file "$sv_dir/d.seed" --for identity > "$sv_dir/mint.d" 2>&1
    "$CX" store-mint-principal --id bench-writer --seed-file "$sv_dir/c.seed" --for grant --caps "read write" > "$sv_dir/mint.c" 2>&1
    sv_ddid="$(grep -o 'did=did:key:[A-Za-z0-9]*' "$sv_dir/mint.d" | head -1 | cut -d= -f2)"
    sv_cdid="$(grep -o 'did=did:key:[A-Za-z0-9]*' "$sv_dir/mint.c" | head -1 | cut -d= -f2)"
    if [[ -z "$sv_ddid" || -z "$sv_cdid" ]]; then
      echo "bench/flow: FAIL — cx store-mint-principal minted no DID; output:" >&2
      tail -5 "$sv_dir/mint.d" "$sv_dir/mint.c" >&2 || true
      fail=1
      sv_p2=""
    fi
  fi
  if [[ -n "${sv_p2:-}" ]]; then
    printf '%s\n' \
      '[cxstore-service' \
      "  [bind addr=\"127.0.0.1:$sv_p1\"]" \
      "  [xsp enabled=true addr=\"127.0.0.1:$sv_p2\"" \
      "    [identity did=$sv_ddid seed-env=CX_XSP_SEED_BENCH_STORE]" \
      "    [grants [grant did=$sv_cdid caps='read write']]]" \
      '  [stores' \
      "    [store name=\"bench\" url=\"file://$sv_dir/store\"]]]" > "$sv_cfg"
    export CX_XSP_SEED_BENCH_STORE="$(cat "$sv_dir/d.seed")"
    export CX_XSP_SEED_BENCH_WRITER="$(cat "$sv_dir/c.seed")"
    "$CX" store-serve --config "$sv_cfg" --allow-net --allow-read --allow-write \
      >"$sv_log" 2>&1 &
    sv_pid=$!
    # the daemon is READY when the XSP port answers — never a fixed sleep,
    # which is either a slow step or a flake depending on the machine. The XSP
    # port, not the store HTTP plane one: the writers speak the store profile.
    sv_up=0
    for _i in $(seq 1 150); do
      if nc -z 127.0.0.1 "$sv_p2" 2>/dev/null; then sv_up=1; break; fi
      kill -0 "$sv_pid" 2>/dev/null || break
      sleep 0.1
    done
    if [[ "$sv_up" != "1" ]]; then
      echo "bench/flow: FAIL — cx store-serve never bound the XSP listener 127.0.0.1:$sv_p2; daemon log:" >&2
      tail -20 "$sv_log" >&2 || true
      kill "$sv_pid" 2>/dev/null || true
      fail=1
    else
      sv_url="cx-store+xsp://127.0.0.1:$sv_p2/bench/"
      sv_runs="${CX_FLOW_BENCH_SERVED_RUNS:-5}"
      sv_one_per_s=0
      for n in 1 8 64; do
        sv_out="$sv_dir/w.$n"
        rm -rf "$sv_out"; mkdir -p "$sv_out"
        t0=$(date +%s%N)
        sv_wpids=()
        for w in $(seq 1 "$n"); do
          CX_FLOW_BENCH_WRITER="${n}x${w}" CX_FLOW_BENCH_STORE="$sv_url" \
          CX_FLOW_BENCH_RUNS="$sv_runs" \
          CX_FLOW_BENCH_XSP_DID="$sv_cdid" \
          CX_FLOW_BENCH_XSP_SEED_ENV=CX_XSP_SEED_BENCH_WRITER \
            "$CX" --allow-all "$HERE/served.cx" >"$sv_out/$w.row" 2>"$sv_out/$w.err" &
          sv_wpids+=($!)
        done
        # A BARE `wait` HERE WAITED FOR THE DAEMON TOO. `$sv_pid` is a
        # background job of this same shell, and `cx store-serve` runs until
        # it is stopped — so the loop could never return even with every
        # writer already finished. Measured 2026-09-08: 43 minutes at 0% CPU
        # while HOLDING THE BUILD SLOT, with four tickets queued behind it
        # including the campaign's batch gate. The by-hand smoke test that
        # said "the shape works end to end" never exercised this line, which
        # is why the defect survived it.
        #
        # So: wait on the WRITERS' OWN pids, and bound the wait — a step that
        # can hang forever is a step that can stop the campaign, and the
        # standing rule is that every wait has a hard timeout.
        sv_deadline=$(( $(date +%s) + ${CX_FLOW_BENCH_SERVED_TIMEOUT:-300} ))
        sv_timeout=0
        while :; do
          sv_left=0
          for wp in "${sv_wpids[@]}"; do
            kill -0 "$wp" 2>/dev/null && sv_left=1
          done
          [[ $sv_left -eq 0 ]] && break
          if (( $(date +%s) > sv_deadline )); then sv_timeout=1; break; fi
          sleep 0.1
        done
        if [[ $sv_timeout -eq 1 ]]; then
          echo "bench/flow: FAIL — served-store writers did not finish within ${CX_FLOW_BENCH_SERVED_TIMEOUT:-300}s (N=$n); killing them by pid" >&2
          kill "${sv_wpids[@]}" 2>/dev/null || true
          fail=1
        fi
        wait "${sv_wpids[@]}" 2>/dev/null || true
        t1=$(date +%s%N)
        # what LANDED, summed from the writers' own counted rows — never from
        # the run count asked for.
        sv_ts=0; sv_bad=0; sv_sum_per_s=0
        for w in $(seq 1 "$n"); do
          row="$(cat "$sv_out/$w.row" 2>/dev/null || true)"
          got="$(field "$row" transitions)"
          if [[ -z "$got" ]]; then
            sv_bad=$(( sv_bad + 1 ))
            [[ "$sv_bad" -le 2 ]] && { echo "bench/flow: writer $w produced no row:" >&2; tail -5 "$sv_out/$w.err" >&2 || true; }
          else
            sv_ts=$(( sv_ts + got ))
            wps="$(field "$row" per-s)"
            [[ -n "$wps" ]] && sv_sum_per_s=$(( sv_sum_per_s + wps ))
          fi
        done
        wall_ns=$(( t1 - t0 ))
        ps=0; [[ "$wall_ns" -gt 0 ]] && ps=$(( sv_ts * 1000000000 / wall_ns ))
        say "  N=$n writer processes: $sv_ts transitions in $(ms_of_ns "$wall_ns") ms → $ps tr/s wall ($sv_bad writer(s) with no row)"
        say "    in-process sum (boot + XSP handshake excluded): $sv_sum_per_s tr/s"
        if [[ "$sv_bad" != "0" ]]; then
          echo "bench/flow: FAIL — $sv_bad of $n served writers produced no row; the row is not a measurement." >&2
          fail=1
        fi
        [[ "$n" == "1" ]] && sv_one_per_s="$ps"
        case "$n" in
          1)  [[ "$FLOOR_SERVED_N1_PER_S"  == "unpinned" ]] || check_ge "served store, 1 writer process"   "$ps" "$FLOOR_SERVED_N1_PER_S"  "tr/s" ;;
          8)  [[ "$FLOOR_SERVED_N8_PER_S"  == "unpinned" ]] || check_ge "served store, 8 writer processes"  "$ps" "$FLOOR_SERVED_N8_PER_S"  "tr/s" ;;
          64) [[ "$FLOOR_SERVED_N64_PER_S" == "unpinned" ]] || check_ge "served store, 64 writer processes" "$ps" "$FLOOR_SERVED_N64_PER_S" "tr/s" ;;
        esac
        if [[ "$n" != "1" && "$sv_one_per_s" -gt 0 ]]; then
          say "    scale vs 1 writer: $(( ps * 100 / sv_one_per_s ))% ($n×)"
        fi
      done
      kill "$sv_pid" 2>/dev/null || true
      wait "$sv_pid" 2>/dev/null || true
    fi
    rm -rf "$sv_dir"
  fi
  if [[ "$FLOOR_SERVED_N1_PER_S" == "unpinned" ]]; then
    say "  floors UNPINNED — this is the FIRST measurement of the row; pin them"
    say "  in this file and in ledger/ in the same commit (§9, WF-14)."
  fi
fi

say ""
if [[ "$fail" != "0" ]]; then
  echo "bench/flow: RED — at least one row missed its pinned floor." >&2
  echo "bench/flow:       The ratchet is not loosened to accommodate a regression (§9, WF-14)." >&2
  exit 1
fi
say "bench/flow: GREEN — every row within its pinned floor."
say "  the racing-advancer row (§9/§11, 8 processes) is real/racing_advancers.cx."
