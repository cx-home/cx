module testenv

import os
import time

// init: the cx processes a test starts read the native tier with the
// host-bound rule off (CX_NATIVE_HOSTBOUND=0) unless the test names the
// switch itself. The rule (cx-core-code#371, RULING (DISPATCHER, DECIDE-1)
// 08:32 ET 12-08 (6)) refuses a unit with more host call sites than native
// operations, and the native set's units are small host-calling bodies
// written to read the generator (a lane, a site, a conversion): with the rule
// on they make no unit at all. The rule is read by its own test
// (native_hostbound_refuse_test.v, CX_NATIVE_HOSTBOUND=1) and by #371's row.
fn init() {
	if os.getenv('CX_NATIVE_HOSTBOUND') == '' {
		os.setenv('CX_NATIVE_HOSTBOUND', '0', false)
	}
}

// testenv — shared environment-prerequisite support for the vcx/tests lanes
// (#318). A bare out-of-tree checkout must never read as a wall of phantom
// regressions: a lane whose prerequisite is absent SELF-SKIPS with a named
// reason instead of failing, and every such skip lands in a ledger the make
// gate prints loudly after the run. The ledger exists because plain `v test`
// suppresses ALL output of a passing test binary — an eprintln alone is
// invisible there (`v -stats test` shows the SKIP lines inline).
//
// The ledger is the DIRECTORY vcx/target/test-skips.d, next to the built
// binary — one file per writing lane, named after that lane, which the make
// digest merges at read time (#1013). It was a single shared append-target
// file until a lost-update race showed up under `make -j`: the writers are
// independent processes and make targets, and the truncation that scoped the
// ledger to one run was inside ONE writer's recipe, so a skip line that landed
// before that truncation was erased from the digest. A writer that owns its
// own file and truncates only that file cannot lose another writer's line, and
// cannot be raced by one. The reset moved to the `skip-ledger-reset` target,
// which every writing lane names as a prerequisite so it is ordered before all
// of them by the dependency graph. See the CX_SKIP_DIR block in the top-level
// Makefile for the full argument.
//
// The directory is resolved relative to THIS source file — never the invoking
// CWD — so lanes behave identically from any directory.

// vcx_target_dir resolves <repo>/vcx/target CWD-independently (@VMODROOT is
// the directory of vcx/v.mod, baked in at compile time).
fn vcx_target_dir() string {
	return os.join_path(@VMODROOT, 'target')
}

// skip_ledger_dir resolves the per-lane skip-ledger directory. Kept in step
// with CX_SKIP_DIR in the top-level Makefile.
fn skip_ledger_dir() string {
	return os.join_path(vcx_target_dir(), 'test-skips.d')
}

// skip_lane ends the CALLING LANE as skipped-with-a-named-reason: the reason
// is printed, written to this lane's own ledger file, and the whole test
// binary exits 0 — counted separately by the gate digest, never
// failing-as-regression (#318).
// Reserve it for absent environment prerequisites that invalidate the whole
// lane (a missing built binary, a required local service); per-case transient
// skips inside a lane stay the existing `eprintln('SKIP …'); return` idiom.
//
// The write TRUNCATES this lane's file rather than appending (#1013). The file
// is named after the lane binary, so no other writer targets it and there is
// no interleaving to preserve; truncating also means a lane re-run by the
// gate's classified serial retry records its skip once instead of twice.
pub fn skip_lane(reason string) {
	lane := os.file_name(os.executable())
	line := 'SKIP ${lane}: ${reason}'
	eprintln(line)
	dir := skip_ledger_dir()
	os.mkdir_all(dir) or {}
	os.write_file(os.join_path(dir, lane), line + '\n') or { exit(0) }
	exit(0)
}

// cx_bin resolves the repo-built cx CLI relative to this source tree — never
// the CWD, which broke every out-of-tree invocation — and self-skips the
// calling lane with a named reason when no binary has been built yet (the #318
// bare-checkout prerequisite: 37 of the 45 http/net lanes exec this binary and
// used to panic-fail without it).
//
// The DEV artifact wins when present (#1312). Every V-test lane declares
// `build-vcx-dev`, so inside `make test` cx-dev is the binary its own
// prerequisite just built; target/cx belongs to the prod lanes running beside
// it, and reaching for that one is what let the two storms clobber each other.
// The prod fallback keeps a prod-only tree (a bare checkout, a release verify)
// working unchanged.
pub fn cx_bin() string {
	dev := os.join_path(vcx_target_dir(), 'cx-dev')
	if os.is_file(dev) {
		return dev
	}
	abs := os.join_path(vcx_target_dir(), 'cx')
	if !os.is_file(abs) {
		skip_lane('missing prerequisite: neither vcx/target/cx-dev nor vcx/target/cx is built — run `make build-vcx-dev` first (#318)')
	}
	return abs
}

// front_door_root resolves the checkout that assembles this repository as a
// pin (deps/<repo>/vcx, K7a and later): examples/, scripts/*.cx and VERSION
// are all repo=cx (RULED: D68a, K7a crossing 2a) and never travel with this
// repository's own checkout, pinned or standalone -- os.dir(@VMODROOT) named
// the front door correctly only while this repository's vcx/ sat directly
// under it (there was no separate checkout to be wrong about). The front
// door that builds this pin sets CX_FRONT_DOOR_ROOT to ITS OWN root, the same
// pattern grader.v's gates_path() and profile_gate.v's load_gate_policy()
// already use for conformance/gates.cxd; a standalone build (no front door)
// falls back to the old @VMODROOT-relative guess, which names this
// repository's own root and finds nothing there -- callers self-skip or
// refuse by name on the resulting absent path, same as any other missing
// prerequisite.
pub fn front_door_root() string {
	envval := os.getenv('CX_FRONT_DOOR_ROOT')
	if envval != '' {
		return envval
	}
	return os.dir(@VMODROOT)
}

// tcc_kit_dir: the tcc the run-time native tier compiles with, beside the
// front door's pinned v — third_party/v/thirdparty/tcc holding BOTH tcc.exe
// and lib/libtcc1.a, the rule of the Makefile's CX_TCC_KIT and of
// native_tcc_dir; '' (after a skip line naming what is missing) when the
// tree has no such kit. cx-core-code#338: an x86 V made with `make` carries
// thirdparty/tcc with tcc.exe but libtcc1.a under lib/tcc/, so cx is built
// with the optimizing compiler's tier there, and a test that skipped on
// tcc.exe alone ran its tcc asserts against a cx that has no tcc.
pub fn tcc_kit_dir() string {
	d := os.join_path(front_door_root(), 'third_party', 'v', 'thirdparty', 'tcc')
	for f in ['tcc.exe', os.join_path('lib', 'libtcc1.a')] {
		if !os.exists(os.join_path(d, f)) {
			println('skip: no tcc kit beside the pinned v (${d}: no ${f}; cx is built without the tcc tier)')
			return ''
		}
	}
	return d
}

// reap_with_parent arms a detached POSIX watchdog that kills `pid` as soon as
// THIS process is gone.
//
// #1297. Every server fixture in this tree already stops its child on the
// normal path — `defer { h2t_stop_server(pid) }`, `proc.signal_kill()`, with
// TERM-then-KILL escalation — and NONE of that runs when the TEST ITSELF is
// SIGKILLed. That is the case that actually leaks: a killed `make test`, a
// Ctrl-C on a gate, or profile_gate's own hang watchdog firing. V's `defer`
// runs on function return, not on signal death, so the child outlives the
// test with `ppid 1` and nothing left to reap it.
//
// Measured on this box 2026-09-07, mid-campaign: two `h2t_srv` servers aged
// 7h20 and 4h07 from a worktree nobody was working in, and three
// daemon/store processes aged over a day — all `ppid 1`, and two of them
// holding PIPEs, which is the #1344 wedge class re-arming itself. They also
// squat the pid/time-salted port windows these fixtures pick from, which is
// how a later run dials a stranger's socket and reports a bogus TLS
// handshake failure.
//
// A POSIX watchdog is the only mechanism robust to SIGKILL of the parent: the
// server cannot be asked to notice (it has no handle on the test), and no
// in-process cleanup runs. The watchdog:
//
//   - exits when EITHER pid is gone, so a RECYCLED parent pid cannot make it
//     linger (the #1336 lesson: a bare pid is a number, not a process);
//   - closes fds 3-6 before doing anything, for exactly #1344's reason — a
//     leaked child that inherits make's jobserver pipe wedges the next
//     parallel make at 0% CPU with no children. Verified on a live gate the
//     same day: the leaked `sleep 3600` fixture holds only fds 1 and 2, which
//     is what the Makefile's JS_CLOSE achieves for the lanes it covers; this
//     watchdog is spawned from inside a test binary, so it closes them itself
//     rather than relying on the lane above it.
//
// Call it AFTER the server is confirmed up, so a fixture that failed to start
// and is being retried on another port does not arm a watchdog for a pid it
// already killed.
pub fn reap_with_parent(pid string) {
	if pid == '' || pid == '0' {
		return
	}
	parent := os.getpid()
	watch := 'while kill -0 ${parent} 2>/dev/null && kill -0 ${pid} 2>/dev/null; do sleep 0.5; done; kill -9 ${pid} 2>/dev/null'
	// A subshell, backgrounded: `os.execute` runs this through `sh -c`, and the
	// trailing `&` means it returns immediately instead of waiting out the
	// watchdog's whole lifetime.
	os.execute('( exec 3<&- 4<&- 5<&- 6<&- 2>/dev/null; ${watch} ) >/dev/null 2>&1 &')
}

// ── readiness: a LOAD-CALIBRATED budget, never a wall-clock constant ────────
//
// Every server fixture in vcx/tests waits for its spawned `cx` server with a
// fixed iteration count — 120 x 250ms here, 60 x 250ms there. That bound is
// load-BLIND: it says nothing about how fast this machine is running right
// now, so on a contended box it fires on a perfectly healthy server and
// reports it as broken. The wave-4 gate lost `xap_umbrella_test` to exactly
// that ("reference web client did not come up on 26889"); the same binary is
// green in isolation.
//
// This repo has already ruled against load-blind deadlines twice — #922/#988
// for the playground auditor (which measures the machine and derives its
// bound) and #1345 for the diagram lane ("the 60s budget stops being a
// statement about the box's load"). Neither generalised to the test
// fixtures. This is that generalisation.
//
// Measured on the playground corpus (2026-08-26, 12 logical cores): 182
// examples in 19.8s idle, 146.6s under 4x oversubscription — a 7.4x uniform
// stretch of every process from one source of contention, with nothing wrong
// anywhere. A `make test` run is 12 parallel V compilations, which is that
// same contention.
//
// PROBE_SRC is the smallest thing the binary can be asked to evaluate, so its
// cost is process spawn + runtime init — precisely the fixed cost a server
// pays before it can bind. The budget is READINESS_SLACK times that, floored
// at READINESS_FLOOR_MS so an IDLE machine keeps exactly the bound the
// fixtures ship with today and nothing gets slower.

const readiness_floor_ms = 30_000
const readiness_slack = 200

// readiness_probe_ms times one trivial grant-free `cx` evaluation on THIS
// machine at THIS moment — process spawn plus runtime init, the fixed cost a
// server pays before it can bind.
//
// Measured per call rather than memoized in a `__global`: the global form put
// this file into V's script mode and silently dropped the rest of the module,
// and the saving was not worth it — the probe is one trivial spawn, a lane
// runs a handful of server fixtures, and re-measuring is actually MORE correct
// because contention during a `make test` run varies across the lane's life.
fn readiness_probe_ms() i64 {
	bin := cx_bin()
	src := os.join_path(os.temp_dir(), 'testenv_probe_${os.getpid()}.cx')
	os.write_file(src, '1\n') or { return 0 }
	defer {
		os.rm(src) or {}
	}
	t0 := time.now()
	os.execute('${bin} ${src}')
	return time.since(t0).milliseconds()
}

// readiness_budget_ms is the wall-clock a server fixture may wait for its
// server to answer, derived from this machine's current cost rather than
// assumed.
pub fn readiness_budget_ms() i64 {
	derived := readiness_probe_ms() * readiness_slack
	return if derived > readiness_floor_ms { derived } else { i64(readiness_floor_ms) }
}

// wait_ready polls `probe` until it answers true or the calibrated budget
// elapses.
//
// It counts ELAPSED TIME, not iterations, which is the second half of the
// fix. The fixtures it replaces looped a fixed number of times around a probe
// that can itself block for a second (`curl --max-time 1`, a 1000ms raw_get),
// so under load the real budget collapsed toward "however long N slow probes
// take" — the loop count stopped meaning anything at exactly the moment the
// bound mattered. A deadline cannot collapse that way.
//
// The final probe runs AFTER the deadline check so a server that becomes
// ready during the last sleep is not reported as down by an off-by-one.
pub fn wait_ready(probe fn () bool) bool {
	budget := readiness_budget_ms()
	t0 := time.now()
	for time.since(t0).milliseconds() < budget {
		if probe() {
			return true
		}
		time.sleep(250 * time.millisecond)
	}
	return probe()
}
