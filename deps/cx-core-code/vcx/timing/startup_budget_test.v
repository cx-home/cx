// startup_budget_test.v — the boot-time budget (#1055), a WALL-CLOCK assertion.
//
// #1216: wall-clock assertions red under the -j gate storm while passing in
// isolation (measured 130 ms alone vs 306–368 ms under -j12 on the same
// binary), and because they lived inside the cli umbrella they landed in the
// suite runner's "real failure (no retry class applies)" bucket — the
// strongest verdict the gate has — on eight of nine gates in one day. The
// bound is a property of the BINARY, not of the machine's load, so the
// assertion belongs where the profile gate already runs: SERIALLY, after the
// -j fan-out has drained. `vcx/timing/` is that lane
// (`make test-vcx-timing`), and `v test vcx/tests/` recurses into every subdirectory (except testdata), so the lane lives BESIDE the suite, not under it.
//
// Nothing about the assertions changed: same budget, same best-of-5 statistic,
// same two probes (`--version`, which reaches no evaluator, and a one-literal
// script, which covers the pre-dispatch walk).
module main

import os
import time
import testenv

// `--version` reaches no evaluator, opens no store, resolves no module: what
// it measures is process start plus whatever `_vinit` decided to do. Any
// future eager init lands on this assertion instead of on a distant lane.
//
// The bound is deliberately loose. Measured warm on an M-series laptop:
// v0.16.0 released 53 ms, this tree 20 ms, and the regressed artifact that
// filed #1055 556 ms. 300 ms sits an order of magnitude above the real cost
// and still an order of magnitude below the regression, so a QUIET box cannot
// flake it and a returning eager-init cannot hide under it.
const cx_startup_budget_ms = 300

// Best-of-N, not mean: scheduler noise can only ADD time, so the minimum is
// the closest estimate of the binary's own cost and the least flakeable
// statistic. A real regression raises the floor and reds every sample.
fn test_version_startup_stays_within_budget() {
	bin := testenv.cx_bin()
	// Warm the page cache and any first-run code-signature check — the pin is
	// on steady-state startup, which is what every gate subprocess pays.
	for _ in 0 .. 2 {
		os.execute('${bin} --version')
	}
	mut best_ms := i64(1 << 40)
	for _ in 0 .. 5 {
		t0 := time.now()
		r := os.execute('${bin} --version')
		ms := time.since(t0).milliseconds()
		assert r.exit_code == 0, 'cx --version failed: ${r.output}'
		assert r.output.contains('cx v'), 'cx --version printed no version line: ${r.output}'
		if ms < best_ms {
			best_ms = ms
		}
	}
	assert best_ms <= cx_startup_budget_ms, 'cx --version startup regressed: best of 5 warm runs was ${best_ms} ms, budget ${cx_startup_budget_ms} ms. Something now runs at boot that the invocation did not ask for — check for a const whose initialiser is a function call, an eager module load, or a store open on the pre-dispatch path (#1055). This lane runs serially after the -j storm (#1216), so load is not the explanation.'
}

// The same budget on a TINY program: `--version` short-circuits before the
// evaluator, so on its own it cannot catch an eager init that hangs off the
// eval path. One trivial script covers the rest of the pre-dispatch walk.
// Its own work is a single literal, so anything above the budget is boot.
fn test_tiny_script_startup_stays_within_budget() {
	bin := testenv.cx_bin()
	f := os.join_path(os.temp_dir(), 'cx_startup_budget_${os.getpid()}.cx')
	os.write_file(f, '[?let [= \$x 1] \$x]\n') or {
		assert false, 'write ${f}: ${err}'
		return
	}
	defer {
		os.rm(f) or {}
	}
	for _ in 0 .. 2 {
		os.execute('${bin} ${f}')
	}
	mut best_ms := i64(1 << 40)
	for _ in 0 .. 5 {
		t0 := time.now()
		r := os.execute('${bin} ${f}')
		ms := time.since(t0).milliseconds()
		assert r.exit_code == 0, 'tiny script failed: ${r.output}'
		if ms < best_ms {
			best_ms = ms
		}
	}
	assert best_ms <= cx_startup_budget_ms, 'tiny-script startup regressed: best of 5 warm runs was ${best_ms} ms, budget ${cx_startup_budget_ms} ms. See #1055; this lane runs serially after the -j storm (#1216), so load is not the explanation.'
}
