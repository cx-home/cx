// channel_timing_test.v — the two channel WALL-CLOCK upper-bound assertions
// (#816): a try-send with NO timeout= polls once and answers at once; a
// try-receive with a ready message returns on the first attempt. The lower
// bounds ("timeout= actually waits", `ms >= 300`) stay in the async umbrella —
// load can only ADD time, so they cannot false-red under the storm.
//
// #1216: these upper bounds red under the -j gate storm (588 ms against a
// 574 ms calibrated budget; 1047 ms against a 1000 ms bound) while passing
// alone, and because they lived inside the async umbrella they landed in the
// suite runner's "real failure (no retry class applies)" bucket. They are
// properties of the evaluator's send / receive paths, not of machine load, so
// they run here — `vcx/timing/`, the serial `test-vcx-timing` lane after
// the -j fan-out drains — with the same programs and the same bounds.
module main

import os
import time
import testenv

fn run_timing_program(src string) os.Result {
	f := os.join_path(os.temp_dir(), 'cx_timing_${os.getpid()}_${src.len}.cx')
	os.write_file(f, src) or { panic('write: ${err}') }
	defer { os.rm(f) or {} }
	return os.execute('${testenv.cx_bin()} --allow-all ${f}')
}

fn test_try_send_without_timeout_is_still_a_zero_wait_poll() {
	// The default MUST NOT change: no timeout= means answer immediately.
	// This is the other half of the fix — a deadline that always applies
	// would be its own defect.
	//
	// The budget is CALIBRATED, not fixed (the #988 discipline): the
	// measured wall includes process spawn + interpreter boot, so the honest
	// assertion is "no slower than a trivial program in the SAME environment,
	// plus a margin well under the sibling test's deliberate 400 ms wait".
	baseline_src := '[?let [= \$x 1] \$x]'
	sw0 := time.new_stopwatch()
	run_timing_program(baseline_src)
	baseline_ms := sw0.elapsed().milliseconds()
	src := '[?let [= \$ch [?channel name="t816n" buffer=1]] ' +
		'[= \$_ [?send "first" to=\$ch]] ' +
		'[?try-send "second" to=\$ch]]'
	sw := time.new_stopwatch()
	r := run_timing_program(src)
	ms := sw.elapsed().milliseconds()
	// R5.13 — a top-level refusal exits 1.
	assert r.exit_code == 1, 'a top-level timeout refusal must exit 1 (R5.13): ${r.exit_code} ${r.output}'
	assert r.output.contains('CXER0201'), 'expected SEND_TIMEOUT, got: ${r.output}'
	budget := if baseline_ms + 250 > 300 { baseline_ms + 250 } else { i64(300) }
	assert ms < budget, 'a try-send with NO timeout= waited ${ms}ms against a ${baseline_ms}ms trivial-run baseline (budget ${budget}ms) — it must poll once, never wait (this lane runs serially after the -j storm, #1216)'
}

fn test_try_receive_with_a_ready_message_does_not_wait() {
	// A satisfiable receive returns on the FIRST attempt: the deadline is
	// an upper bound on waiting, never a delay imposed on success.
	src := '[?let [= \$ch [?channel name="t816h" buffer=1]] ' +
		'[= \$_ [?send "hi" to=\$ch]] ' +
		'[?try-receive from=\$ch timeout=5s]]'
	sw := time.new_stopwatch()
	r := run_timing_program(src)
	ms := sw.elapsed().milliseconds()
	assert r.exit_code == 0, 'errored: ${r.output}'
	assert r.output.contains('hi'), 'expected the queued message, got: ${r.output}'
	assert ms < 1000, 'a ready message waited ${ms}ms — the deadline is a bound, not a delay (this lane runs serially after the -j storm, #1216)'
}
