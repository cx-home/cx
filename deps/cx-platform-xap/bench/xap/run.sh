#!/usr/bin/env bash
# bench/xap/run.sh — the #608 xap/fabric throughput harness. Runs every
# scenario against vcx/target/cx, collects [bench-row …] lines, and emits a
# canonical [bench-report …] to vcx/target/bench-report.cx (and stdout).
# Gates nothing: numbers are environment-sensitive evidence, not assertions.
#
#   bench/xap/run.sh [K]        # K = scale knob (default 500)
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# CX_BIN overrides; otherwise the DEV artifact its `make bench-xap`
# prerequisite builds (#1312 gave the dev CLI its own path), falling back to
# the shipped one. Before the split both names were the same file, so this
# harness measured whichever build wrote target/cx last.
CX="${CX_BIN:-$ROOT/vcx/target/cx-dev}"
[ -x "$CX" ] || CX="$ROOT/vcx/target/cx"
[ -x "$CX" ] || { echo "FAIL: build first (make build-vcx-dev)"; exit 1; }
K="${1:-500}"
TMP="$(mktemp -d /tmp/cx-bench-xap.XXXXXX)"
ROWS="$TMP/rows.txt"
trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$TMP"' EXIT
cd "$ROOT"

row() { grep -h 'bench-row' >>"$ROWS" || true; }

echo "── commit latency ──"
BENCH_N="$K" BENCH_VARIANT=unbound \
  "$CX" --allow-clock --allow-env bench/xap/commit_latency.cx | tee /dev/stderr | row
BENCH_N="$K" BENCH_VARIANT=journal-file BENCH_JOURNAL="file://$TMP/cl-j" \
  "$CX" --allow-clock --allow-env --allow-read --allow-write bench/xap/commit_latency.cx | tee /dev/stderr | row
BENCH_N="$K" BENCH_VARIANT=journal-ckpt BENCH_JOURNAL="file://$TMP/cl-jc" BENCH_CKPT="file://$TMP/cl-c" \
  "$CX" --allow-clock --allow-env --allow-read --allow-write bench/xap/commit_latency.cx | tee /dev/stderr | row

echo "── boot replay ──"
BENCH_K="$K" BENCH_VARIANT=replay-full BENCH_JOURNAL="file://$TMP/br-f" \
  "$CX" --allow-clock --allow-env --allow-read --allow-write bench/xap/boot_replay.cx | tee /dev/stderr | row
BENCH_K="$K" BENCH_VARIANT=replay-ckpt BENCH_JOURNAL="file://$TMP/br-c" BENCH_CKPT="file://$TMP/br-cc" \
  "$CX" --allow-clock --allow-env --allow-read --allow-write bench/xap/boot_replay.cx | tee /dev/stderr | row

echo "── render cost ──"
BENCH_K="$K" BENCH_PORT=28901 \
  "$CX" --allow-clock --allow-env --allow-net=127.0.0.1:28901 bench/xap/render_cost.cx | tee /dev/stderr | row

echo "── ingest (embedded) ──"
BENCH_K="$K" BENCH_EVID="file://$TMP/ie-e" \
  "$CX" --allow-env --allow-read --allow-write bench/xap/seed_evidence.cx >/dev/null
BENCH_K="$K" BENCH_VARIANT=embedded BENCH_EVID="file://$TMP/ie-e" \
  "$CX" --allow-clock --allow-env --allow-read --allow-write bench/xap/ingest_throughput.cx | tee /dev/stderr | row

echo "── ingest (remote xsp, journal-bound: the production topology) ──"
# Bench-only identity: the RFC 8032/7748 TEST vectors the conformance suite
# uses — never deployment credentials.
DID='did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw'
SEED='9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'
HOST_DID='did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT'
export CX_FABRIC_SEED='4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb'
PORT=28920; HPORT=29020
cat >"$TMP/fabric.service.cx" <<CFG
[fabric-service
  [bind addr="127.0.0.1:$PORT"]
  [health addr="127.0.0.1:$HPORT"]
  [identity did="$HOST_DID" seed-env="CX_FABRIC_SEED"]
  [policy mode="mutual"]
  [limits pending-window=64 liveness-ms=30000 request-timeout-ms=10000]
  [fabrics [fabric name="main" store="file://$TMP/daemon-store" tenant="bench"]]
  [principals
    [principal did="$DID"
      [grant action="publish" scope="*"]
      [grant action="consume" scope="*"]
      [grant action="observe" scope="*"]]]]
CFG
"$CX" fabric-serve --config "$TMP/fabric.service.cx" --allow-read --allow-write \
  --allow-net=127.0.0.1:$PORT --allow-net=127.0.0.1:$HPORT --allow-env >"$TMP/daemon.log" 2>&1 &
DAEMON=$!
for _ in $(seq 1 100); do
  # RULED: SPG-1 (#916) — capture, then match. As a pipeline under
  # pipefail, grep -q's early exit SIGPIPEs curl (141), so a READY daemon
  # could read as not-ready and this probe would spin the full 100 rounds.
  ready="$(curl -s "http://127.0.0.1:$HPORT/ready" 2>/dev/null)"
  grep -q 'accepting true' <<< "$ready" && break
  sleep 0.1
done
BENCH_K="$K" BENCH_XSP="xsp://127.0.0.1:$PORT" BENCH_DID="$DID" BENCH_SEED="$SEED" \
  "$CX" --allow-env --allow-net=127.0.0.1:$PORT bench/xap/seed_evidence.cx >/dev/null
BENCH_K="$K" BENCH_VARIANT=remote-journal BENCH_XSP="xsp://127.0.0.1:$PORT" \
  BENCH_DID="$DID" BENCH_SEED="$SEED" BENCH_JOURNAL="xsp" \
  "$CX" --allow-clock --allow-env --allow-net=127.0.0.1:$PORT bench/xap/ingest_throughput.cx | tee /dev/stderr | row
kill "$DAEMON" 2>/dev/null

echo "── report ──"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)@$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo nogit)"
BENCH_ROWS="$ROWS" BENCH_STAMP="$STAMP" \
  "$CX" --allow-env --allow-read bench/xap/aggregate.cx | tee "$ROOT/vcx/target/bench-report.cx"
echo
echo "report → vcx/target/bench-report.cx"
