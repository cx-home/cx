#!/bin/zsh
# #63/#58/#145 concurrency-soundness gate.
#
# Asserts the collector exhibits ZERO sweep-while-live under the multi-mutator
# stressors that reproduced the residual GC UAF — multi-reactor HTTP (CX_HTTP_N>=8)
# and concurrent [?worker] threads (the §10.4.6 DEFAULT; env pinned empty) and the [par] paths (§7.3,
# §8.10.5; cx-private#1923) — using the passive
# detector ORACLE (tag 0xbf1 = a freed map-key buffer read in map_clone_string),
# plus a crash count. The oracle is masking-proof: a freed-buffer read is caught
# deterministically at the use site regardless of timing, so 0 catches means no
# sweep-while-live occurred (not that it was raced away). FAILS (exit 1) on any
# catch or crash.
#
# CRITICAL (#145): the ORACLE LIVES IN THE FORK (third_party/v) under -d vgc_passive
# -d vgc_nosweep. If the fork lacks the instrument, V compiles those defines as no-op
# bools and the 0xbf1 grep can NEVER match — a HOLLOW gate that only checks crashes
# (this was the state before #145; prior "0/40 oracle" claims were measured against a
# diagnostic fork branch, not the shipping fork). The build step below ABORTS if the
# detector binary does not actually contain the oracle (canary check), so the gate can
# never silently regress to hollow again.
#
# The #145 churn-cadence stressor (serve_churn_heavy.cx, CX_HTTP_GC_KB) exercises the
# PR #144 production collection cadence (collect on allocation churn, far more frequent
# than the old request-count default) at high reactor count — the configuration that is
# the #145 acceptance criterion. Until the multi-reactor vgc residual is fixed, this
# stressor FAILS on the shipping binary BY DESIGN (it is catching a real, reproduced UAF
# — see memory project_issue145_multireactor_verify.md); single-reactor (CX_HTTP_N=1) is
# verified sound and is the interim production posture.
#
# The cooperative-safepoint collector is the DEFAULT (-gc e); -d vgc_legacy_stw reverts
# to the old mach-suspend collector. BOTH reproduce the #145 residual (it is vgc-common,
# not cooperative-specific); boehm is clean.
#
# Usage:
#   scripts/concurrency_soundness_gate.sh                       # builds + tests the shipping default
#   CX_SOUNDNESS_BIN=vcx/target/cx_legacy_det scripts/...        # test a prebuilt detector binary
#   CX_GC='-gc e -d vgc_legacy_stw' scripts/...                  # exercise the legacy collector
#   SOUNDNESS_ROUNDS=20 scripts/...                             # override round count
#   SOUNDNESS_N=24 scripts/...                                  # override reactor count for churn stressor
set -u
ROUNDS=${SOUNDNESS_ROUNDS:-15}
NREACT=${SOUNDNESS_N:-16}
ROOT=${0:A:h:h}
# Since the repository split the collector's stressor fixtures and the cx sources live in
# cx-core-code's pinned checkout (cx-private#1893: the gate still read $ROOT/vcx and built
# `v cmd/` with no deps paths, so it could not build, and its workers stressor counted a
# missing fixture as 30 "crashes").
CORE=$ROOT/deps/cx-core-code/vcx
FIX=$CORE/tests/soundness
GCMODE=${CX_GC:-"-gc e"}
PORT=9031
# VFORK_ROOT: the patched-V fork tree the gate builds with and checks the oracle
# in. Defaults to the shipping submodule; a fork-upgrade spike points it at the
# candidate clone (#657) so the gate can arbitrate BEFORE the pin moves.
VFORK_ROOT=${VFORK_ROOT:-$ROOT/third_party/v}

# ANTI-HOLLOW CANARY (#145): the masking-proof oracle lives in the fork. If the fork
# does not actually contain it, the -d vgc_passive define is a no-op and 0xbf1 can never
# fire — the gate would PASS vacuously. Refuse to run in that state.
if ! grep -q 'fn vgc_uaf_check_buf' $VFORK_ROOT/vlib/builtin/vgc_d_vgc.c.v 2>/dev/null; then
  echo "[gate] ABORT: fork ($VFORK_ROOT) lacks the passive oracle (vgc_uaf_check_buf)."
  echo "[gate] The -d vgc_passive build would be HOLLOW (0xbf1 can never match). Port the"
  echo "[gate] oracle into the shipping fork first (see #145). Refusing to run a vacuous gate."
  exit 2
fi

# TWO builds, TWO independent signals — they must NOT be conflated (2026-07-01):
#   BIN  = -d vgc_passive -d vgc_nosweep detector → the bf1 ORACLE (masking-proof
#          sweep-while-live). CRASHES on this build are NOT counted: with sweep
#          disabled the reactor's per-request transients are never reclaimed, so the
#          big-string churn handler balloons RSS to multi-GB and OOMs — a DETECTOR
#          ARTIFACT that is memory-pressure-variable and has nothing to do with a UAF.
#          (This exact confound produced a false "#145 regressed" verdict on 06-30:
#          bf1=0 but crash=1..5 = pure nosweep-OOM.) Only 0xbf1 counts on BIN.
#   CRASHBIN = the REAL-SWEEP shipping collector (${GCMODE}, no nosweep). Real sweep +
#          the #131 churn-collect bound RSS, so a crash here is a GENUINE fault (UAF
#          segfault or a real OOM), not a nosweep artifact. Crashes counted on CRASHBIN.
# -d cx_platform is REQUIRED since the I3 ring split moved the http/serve
# primitives into the platform module: without it the serve fixtures die at
# boot with 'no callable "http-serve"' and the kill-0 probe counts every
# round as a "crash" — a deterministic false red that (2026-08-14, found at
# the #743 battery re-run) had silently disarmed the http/churn stressors.
PLATFORM_DEFINES="-d cx_platform -d cx_db_sqlite -d cx_db_redis"
# core_cli OUT DFLAGS: the cx cli built the way `make build-vcx` builds it (cx-core-code's `cli`
# recipe over this tree's deps.cxd — the platform profile and engines above come with it), to OUT,
# with the gate's collector mode and extra defines.
# TOOL_CX: the cx that runs the recipe's darwin helpers (portable_links, check_archive_alignment —
# cx programs since CXMACH-1; without it the recipe called the retired .sh and the darwin build died
# with 127, cx-private#2011), as the root Makefile passes it.
TOOL_CX=${TOOL_CX:-$ROOT/vcx/target/tool-cx}
core_cli() {
  make -s -C $CORE DEPS_CXD_PATH=$ROOT/deps.cxd DEPS_ROOT_PATH=$ROOT/deps CX_V_PIN=$VFORK_ROOT/v \
    DEPS_THIRD_PARTY_PATH=$ROOT CX_STAMP_ROOT=$ROOT DEPS_EXTRA_VPATH=$ROOT/vcx TOOL_CX=$TOOL_CX \
    cli CLI="$1" CX_GC="$GCMODE" CX_DFLAGS="$2"
}
# http_load: the HTTP stressors' load — wrk, or ApacheBench where wrk is absent (box-2 has no
# wrk; without a fallback every HTTP stressor was skipped and reported 0 of 0).
if command -v wrk >/dev/null 2>&1; then
  http_load() { wrk -t12 -c200 -d3s http://127.0.0.1:$PORT/ >/dev/null 2>&1; }
elif command -v ab >/dev/null 2>&1; then
  http_load() { ab -q -k -c 200 -t 3 -n 100000000 http://127.0.0.1:$PORT/ >/dev/null 2>&1; }
fi
# ONE RUN PER BOX (cx-private#2021): every run binds the same $PORT and the stressors' servers carry the
# same names, so two runs at once (a release train's gate beside a branch's test-vcx-sanitize, 2026-11-10)
# killed each other's servers and read the kills as real-sweep crashes (http 15/15, churn 13/15). A run
# takes the box-wide lock below before its first server and holds it to its exit; a second run waits for
# it (a dead holder's lock is taken), and gives up as SETUP after SOUNDNESS_LOCK_WAIT seconds.
# The lock is taken BEFORE the two gate binaries are built: two runs started together in one tree both
# built $CORE/target/cx_soundness_gate at once, and one's strip found the file the other was relinking
# ("BUILD FAIL (detector)", box-2 19:46 ET 11-10, a merged-head pair on 84eb92e0c).
# cleanup kills only the server pids THIS run recorded (each background server's $! goes into
# $GATE_LOCK/pids): never a pattern, never another run's process. A dead holder's lock is taken only after
# the server pids IT recorded are killed (each checked to still be a fixture under $FIX first, so a reused
# pid is never hit), which is what keeps an aborted run's server off the port (#743).
GATE_LOCK=${SOUNDNESS_LOCK:-/tmp/cx-concurrency-soundness-gate.lock}
gate_lock_wait=${SOUNDNESS_LOCK_WAIT:-7200}; gate_lock_t0=$SECONDS; gate_lock_said=0
until mkdir $GATE_LOCK 2>/dev/null; do
  holder=$(cat $GATE_LOCK/pid 2>/dev/null)
  if [ -n "$holder" ] && ! kill -0 $holder 2>/dev/null; then
    echo "[gate] taking the lock of a dead run (pid $holder)"
    for p in $(cat $GATE_LOCK/pids 2>/dev/null); do
      case "$(ps -o command= -p $p 2>/dev/null)" in *"$FIX/"*) kill -9 $p 2>/dev/null ;; esac
    done
    rm -rf $GATE_LOCK; continue
  fi
  [ $gate_lock_said -eq 0 ] && { echo "[gate] another soundness gate runs (pid ${holder:-?}, $GATE_LOCK): waiting"; gate_lock_said=1; }
  [ $(( SECONDS - gate_lock_t0 )) -gt $gate_lock_wait ] && { echo "[gate] SETUP FAIL: the soundness-gate lock $GATE_LOCK held over ${gate_lock_wait} s (pid ${holder:-?})"; exit 2; }
  sleep 10
done
echo $$ > $GATE_LOCK/pid
GATE_PIDS=$GATE_LOCK/pids; : > $GATE_PIDS
record_pid() { echo $1 >> $GATE_PIDS; } # every background server's $!, also from $(...) subshells
cleanup() { local p; for p in $(cat $GATE_PIDS 2>/dev/null); do kill -9 $p 2>/dev/null; done; : > $GATE_PIDS; }
trap 'cleanup; rm -rf $GATE_LOCK' EXIT

BIN=${CX_SOUNDNESS_BIN:-}
if [ -z "$BIN" ]; then
  BIN=$CORE/target/cx_soundness_gate
  echo "[gate] building bf1 detector: $GCMODE -d vgc_passive -d vgc_nosweep"
  core_cli $BIN "-d vgc_passive -d vgc_nosweep" || { echo "[gate] BUILD FAIL (detector)"; exit 2; }
fi
[ -x "$BIN" ] || { echo "[gate] no detector binary: $BIN"; exit 2; }

CRASHBIN=${CX_CRASH_BIN:-}
if [ -z "$CRASHBIN" ]; then
  CRASHBIN=$CORE/target/cx_crash_gate
  echo "[gate] building real-sweep crash binary: $GCMODE (no nosweep)"
  core_cli $CRASHBIN "" || { echo "[gate] BUILD FAIL (crash bin)"; exit 2; }
fi
[ -x "$CRASHBIN" ] || { echo "[gate] no crash binary: $CRASHBIN"; exit 2; }

# PER-STRESSOR logs (2026-07-01): a single shared log conflated the HTTP and
# worker stressors' bf1 counts — every catch was attributable to any of them, which
# mis-directed a whole investigation cycle (#145 "regressed" verdicts that were
# actually the #58 worker path). Each stressor now gets its own log + verdict line.
log_http=$(mktemp); log_churn=$(mktemp); log_workers=$(mktemp); log_mainloop=$(mktemp); log_par=$(mktemp)

# cleanup is used by the boot-sanity block below, so it must be defined (and
# trapped) BEFORE it — the original placement after that block made the
# pre-boot `cleanup` calls "command not found" no-ops (set -u, no -e), so a
# stale server from an aborted earlier run could keep the port and answer the
# boot probe / stressors in place of the freshly-built binary (#743).
#

# Boot sanity (2026-08-14, #743 battery repair): a serve fixture that cannot
# even BIND (stdlib-surface drift, a missing pack/define) must fail the gate
# as SETUP, never as a verdict — exactly this rot (no callable "http-serve"
# after the I3 ring split dropped -d cx_platform from the gate builds) read
# as deterministic "real-sweep crashes" through the kill-0 probe.
if typeset -f http_load >/dev/null; then
  for fixf in serve57.cx serve_churn_heavy.cx serve_mainloop.cx; do
    cleanup; sleep 0.2
    bootlog=$(mktemp)
    "$CRASHBIN" --allow-all $FIX/$fixf >/dev/null 2>$bootlog &
    BPID=$!; record_pid $BPID; bound=0
    for i in $(seq 1 20); do nc -z 127.0.0.1 $PORT 2>/dev/null && { bound=1; break; }; sleep 0.5; done
    kill -9 $BPID 2>/dev/null
    if [ $bound -ne 1 ]; then
      echo "[gate] SETUP FAIL: $fixf never bound port $PORT — $(head -1 $bootlog)"
      exit 2
    fi
  done
  cleanup
fi
crash_http=0; crash_churn=0; crash_workers=0; crash_mainloop=0; crash_par=0
# The [par] stressor (cx-private#1923 §2): the parallel paths the multi-core ledger measures — [?map … [par K]]
# (code.md §8.10.5) at K = 28 and 56 (the box-2 box's cores, and 2x oversubscribed) and [?for … [par] …] (§7.3) —
# each item churning string-keyed maps at a forced collection cadence. Its own value-integrity oracle (every
# chunk's answer is known by construction) exits non-zero on a wrong value; the fixture lives beside this gate.
PARFIX=$ROOT/vcx/tests/soundness/par_churn.cx
[ -f $PARFIX ] || { echo "[gate] SETUP FAIL: no [par] stressor at $PARFIX"; exit 2; }

# --- multi-reactor HTTP (the #63 reactor stressor) ---
# Needs `wrk` or `ab` for load (http_load). If both are absent, skip the HTTP stressor (the worker stressor below
# still exercises the multi-mutator UAF) rather than false-fail.
if ! typeset -f http_load >/dev/null; then
  echo "[gate] WARNING: neither wrk nor ab found — skipping HTTP stressor, running worker stressor only"
  ROUNDS_HTTP=0
else
  ROUNDS_HTTP=$ROUNDS
fi
for r in $(seq 1 $ROUNDS_HTTP); do
  cleanup; sleep 0.3
  CX_HTTP_N=8 "$BIN" --allow-all $FIX/serve57.cx >/dev/null 2>>$log_http &
  SRV=$!; record_pid $SRV; bound=0
  for i in $(seq 1 20); do nc -z 127.0.0.1 $PORT 2>/dev/null && { bound=1; break; }; sleep 0.5; done
  if [ $bound -eq 1 ]; then http_load; fi
  sleep 0.3
  kill -9 $SRV 2>/dev/null # crash NOT counted on the nosweep detector (OOM artifact) — see crash pass
done

# --- #145 churn-cadence multi-reactor HTTP (the PR #144 production config) ---
# Clone-heavy handler (many short string-keyed bindings) + CX_HTTP_GC_KB churn cadence at
# high reactor count — the configuration that historically reproduced the residual
# sweep-while-live. bf1 is the arbiter here; under -d vgc_nosweep this handler's big
# per-request strings are never reclaimed, so RSS balloons and it may OOM mid-round — that
# OOM is NOT counted (crash detection is the separate real-sweep pass below).
if typeset -f http_load >/dev/null; then
  for r in $(seq 1 $ROUNDS); do
    cleanup; sleep 0.3
    CX_HTTP_N=$NREACT CX_HTTP_GC_KB=4 "$BIN" --allow-all $FIX/serve_churn_heavy.cx >/dev/null 2>>$log_churn &
    SRV=$!; record_pid $SRV; bound=0
    for i in $(seq 1 30); do nc -z 127.0.0.1 $PORT 2>/dev/null && { bound=1; break; }; sleep 0.5; done
    if [ $bound -eq 1 ]; then http_load; fi
    sleep 0.3
    kill -9 $SRV 2>/dev/null # crash NOT counted (nosweep-OOM) — see crash pass
  done
fi

# --- concurrent workers (the #58 worker stressor) — bf1 detection only ---
# Runs in the DEFAULT env (CX_WORKER_THREADS pinned empty = concurrent, the §10.4.6
# semantics — graduated once the #58-lineage UAF was fixed).
# workers8 = the high-power amplifier; workers4_20k asserts the default-adjacent
# concurrency level explicitly (soundness must hold at EVERY worker count —
# rarity at low N is detection power, not safety).
for r in $(seq 1 $ROUNDS); do
  CX_WORKER_THREADS= VGC_NEXT_GC_MB=4 VGC_PACE_MB=0 "$BIN" $FIX/workers8.cx >/dev/null 2>>$log_workers
  CX_WORKER_THREADS= VGC_NEXT_GC_MB=1 VGC_PACE_MB=0 "$BIN" $FIX/workers4_20k.cx >/dev/null 2>>$log_workers
done

# --- [par] workers (cx-private#1923) — bf1 detection only on the detector build ---
for r in $(seq 1 $ROUNDS); do
  VGC_NEXT_GC_MB=4 VGC_PACE_MB=0 "$BIN" --allow-all $PARFIX 28 2000 200 >/dev/null 2>>$log_par
  VGC_NEXT_GC_MB=4 VGC_PACE_MB=0 "$BIN" --allow-all $PARFIX 56 2000 200 >/dev/null 2>>$log_par
done

# --- #57 FIELD SHAPE: DEFAULT-env multi-reactor serve + busy ALLOCATING MAIN thread ---
# No CX_HTTP_N / CX_WORKER_THREADS overrides: this is the stock posture the field
# workload (the external reference instance) runs — reactors at the default fan-out plus the main thread
# evaluating an allocation-heavy loop. Multi-mutator by default; previously uncovered.
if typeset -f http_load >/dev/null; then
  for r in $(seq 1 $ROUNDS); do
    cleanup; sleep 0.3
    VGC_NEXT_GC_MB=4 VGC_PACE_MB=0 "$BIN" --allow-all $FIX/serve_mainloop.cx >/dev/null 2>>$log_mainloop &
    SRV=$!; record_pid $SRV; bound=0
    for i in $(seq 1 20); do nc -z 127.0.0.1 $PORT 2>/dev/null && { bound=1; break; }; sleep 0.5; done
    if [ $bound -eq 1 ]; then http_load; fi
    sleep 0.3
    kill -9 $SRV 2>/dev/null # crash NOT counted on the nosweep detector — see crash pass
  done
fi

# ============================================================================
# CRASH-DETECTION PASS — on the REAL-SWEEP collector (CRASHBIN), where memory IS
# reclaimed, so a process death is a GENUINE fault (UAF segfault / real OOM), not the
# nosweep artifact above. bf1 output from this pass (if any) also counts (grep is over
# the shared $log). This pass is what makes crash>0 trustworthy.
# ============================================================================
crashlog_http=$(mktemp); crashlog_churn=$(mktemp); crashlog_mainloop=$(mktemp); crashlog_workers=$(mktemp); crashlog_par=$(mktemp)
run_serve_crash_rounds() { # fixf, n (empty = default fan-out), env_extra, crashlog; echoes crash count
  local fixf=$1 n=$2 env_extra=$3 clog=$4 cnt=0
  for r in $(seq 1 $ROUNDS); do
    cleanup; sleep 0.3
    env ${n:+CX_HTTP_N=$n} ${env_extra:+${=env_extra}} "$CRASHBIN" --allow-all $FIX/$fixf >/dev/null 2>>$clog &
    local SRV=$! bound=0; record_pid $SRV
    for i in $(seq 1 30); do nc -z 127.0.0.1 $PORT 2>/dev/null && { bound=1; break; }; sleep 0.5; done
    [ $bound -eq 1 ] && http_load
    sleep 0.3
    kill -0 $SRV 2>/dev/null || cnt=$((cnt+1))
    kill -9 $SRV 2>/dev/null
  done
  echo $cnt
}
if typeset -f http_load >/dev/null; then
  crash_http=$(run_serve_crash_rounds serve57.cx 8 "" $crashlog_http)
  crash_churn=$(run_serve_crash_rounds serve_churn_heavy.cx $NREACT "CX_HTTP_GC_KB=4" $crashlog_churn)
  crash_mainloop=$(run_serve_crash_rounds serve_mainloop.cx "" "" $crashlog_mainloop)
fi
for r in $(seq 1 $ROUNDS); do
  CX_WORKER_THREADS= VGC_NEXT_GC_MB=4 VGC_PACE_MB=0 "$CRASHBIN" $FIX/workers8.cx >/dev/null 2>>$crashlog_workers
  [ $? -ne 0 ] && crash_workers=$((crash_workers+1))
  CX_WORKER_THREADS= VGC_NEXT_GC_MB=1 VGC_PACE_MB=0 "$CRASHBIN" $FIX/workers4_20k.cx >/dev/null 2>>$crashlog_workers
  [ $? -ne 0 ] && crash_workers=$((crash_workers+1))
done

# [par] on the real-sweep build: a death OR a wrong value (the fixture's oracle exits 1) is a fault.
for r in $(seq 1 $ROUNDS); do
  for k in 28 56; do
    VGC_NEXT_GC_MB=4 VGC_PACE_MB=0 "$CRASHBIN" --allow-all $PARFIX $k 4000 200 >/dev/null 2>>$crashlog_par
    [ $? -ne 0 ] && crash_par=$((crash_par+1))
  done
done

# --- V-thread RETURN-BOX integrity (v4 addendum, STW-HARDENING-2026-07.md §8) ---
# A checksummed multi-worker allocate/discard loop at a forced high collection
# cadence. VALUE-INTEGRITY oracle: the exit->join return-box UAF recycles the
# swept box before the waiter reads it, so by read time the slot is usually
# REALLOCATED (alloc bit set, someone else's live data) — the bf1 detector,
# which watches freed-buffer reads, is structurally blind to it. Only the
# checksum sees the corruption (pre-fix: 6/6 rounds corrupt at this cadence on
# the pacer tree; 1/6 frequency-matched on the pre-pacer tree).
echo "[gate] building vthread-ret checksum stressor (plain ${GCMODE})"
RETBIN=$(mktemp -d)/hot_ret
# VFORK_V: the V compiler BINARY to build stressors with. Defaults to the fork
# tree's ./v; the docker gate passes its container-built linux compiler here
# (the mounted tree's ./v is a macOS Mach-O — exec-format error on linux).
VFORK_V=${VFORK_V:-$VFORK_ROOT/v}
VNOBUGREPORT=1 $VFORK_V ${=GCMODE} -o $RETBIN $VFORK_ROOT/bench/parallel-alloc/hot_loop_rss/hot_loop_rss.v >/dev/null 2>&1 \
  || { echo "[gate] ABORT: vthread-ret stressor build failed"; exit 2; }
RET_EXPECT=298074064 # acc for 4 workers x 2,000,000 iterations (deterministic)
ret_corrupt=0
for r in $(seq 1 $ROUNDS); do
  out=$(VGC_NEXT_GC_MB=8 $RETBIN 4 2000000 2>/dev/null)
  case "$out" in
    *"acc=${RET_EXPECT} "*) ;;
    *) ret_corrupt=$((ret_corrupt+1)) ;;
  esac
done

# PER-STRESSOR verdicts: bf1 catches from the detector pass AND the real-sweep pass.
fail=0
echo "[gate] stressor=vthread-ret rounds=$ROUNDS checksum-corruptions=$ret_corrupt"
[ "$ret_corrupt" -ne 0 ] && { echo "[gate]   -> FAIL: thread-return-box result corruption (exit->join UAF; STW-HARDENING-2026-07.md §8)"; fail=1; }
for s in http churn mainloop workers par; do
  eval "dlog=\$log_$s; clog=\$crashlog_$s; scrash=\$crash_$s"
  scatch=$(cat $dlog $clog 2>/dev/null | grep -c 'tag=0x[0-9a-f]*bf1 ')
  echo "[gate] stressor=$s rounds=$ROUNDS oracle-catches(0xbf1)=$scatch real-sweep-crashes=$scrash"
  [ "$scatch" -ne 0 ] && { echo "[gate]   -> FAIL: sweep-while-live UAF on the $s stressor (#63/#58/#145)"; fail=1; }
  [ "$scrash" -ne 0 ] && { echo "[gate]   -> FAIL: real-sweep crash on the $s stressor (genuine fault, not nosweep-OOM; on par also a wrong value)"; fail=1; }
done
if [ $fail -ne 0 ]; then
  echo "[gate] CONCURRENCY-SOUNDNESS: FAIL"
  exit 1
fi
echo "[gate] CONCURRENCY-SOUNDNESS: PASS"
exit 0
