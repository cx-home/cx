// sched_wall_clock_test.v — the PRODUCTION `:wall` clock (#1358, RULED:
// 1358-a…-d). Every assertion here has elapsed real time as its subject, which
// is why the lane is `vcx/timing/` and not `vcx/tests/`: these run serially
// after the -j fan-out drains (#1216), in the same quiet context the profile
// gate gets.
//
// WHAT THIS LANE EXISTS TO CATCH. Before #1358 `sch_fire_due` had exactly one
// caller — the `test-clock-advance` drain — and `clock_mode` was hard-set to
// `'manual'` at construction with nothing anywhere assigning `'wall'`. So NO
// armed timer ever fired outside the test harness: supervise's backoff, every
// flow `deadline=`, and every `[$sched:after]` in a real program were inert.
// The 41-case `:manual` corpus could not see any of it, because a manual clock
// is exactly what it pins. This lane is the other half of that corpus — the
// same verbs graded against the clock a shipped binary actually runs.
//
// BOUNDS ARE ONE-SIDED ON PURPOSE (the #988 / #1216 discipline). Load can only
// ADD time, so every assertion here is a LOWER bound ("it fired at all", "at
// least three ticks") or a state check ("still armed"), never an upper bound on
// when a fire landed. A busy box cannot false-red them.
module main

import os
import testenv

fn run_sched_program(tag string, src string) os.Result {
	f := os.join_path(os.temp_dir(), 'cx_sched_wall_${os.getpid()}_${tag}.cx')
	os.write_file(f, src) or { panic('write: ${err}') }
	defer { os.rm(f) or {} }
	return os.execute('${testenv.cx_bin()} --allow-all ${f}')
}

fn run_sched_program_manual(tag string, src string) os.Result {
	f := os.join_path(os.temp_dir(), 'cx_sched_man_${os.getpid()}_${tag}.cx')
	os.write_file(f, src) or { panic('write: ${err}') }
	defer { os.rm(f) or {} }
	return os.execute('${testenv.cx_bin()} --allow-all --manual-clock ${f}')
}

const lib_sched = "[?lib 'cx-stdlib/sched']\n"

// 1358-d case 1 — the shipped binary reports the production clock.
//
// This is the assertion whose absence let the whole defect stand: sched-005
// pins `':manual'`, and with `:manual` also the production default there was no
// case anywhere that could tell the two postures apart.
fn test_clock_mode_is_wall_under_a_plain_run() {
	r := run_sched_program('mode', lib_sched + '[\$sched:clock-mode]\n')
	assert r.exit_code == 0, 'clock-mode run failed: ${r.output}'
	assert r.output.contains(':wall'), 'expected :wall, got: ${r.output}'
}

// 1358-d case 2 — the filing's own repro, verbatim: a 100 ms one-shot is
// `fired` on the far side of a 600 ms sleep. Before the safepoint pump this
// answered `armed`, and the sleep genuinely elapsed while it did.
fn test_after_fires_across_a_sleep() {
	src := lib_sched +
		'[?let [= \$t [\$sched:after 100ms [?fn [] :tick]]]\n' +
		'[= \$_ [?sleep 600ms]]\n' +
		'[\$sched:timer-state \$t]]\n'
	r := run_sched_program('after', src)
	assert r.exit_code == 0, 'after-across-sleep failed: ${r.output}'
	assert r.output.contains('fired'), 'timer did not fire across a sleep: ${r.output}'
}

// 1358-d case 3 — the supervise shape (stdlib/supervise.cx's backoff wait): a
// channel fire value delivered to a BLOCKING receive. The receive is itself the
// safepoint that fires the timer, so this is the one case where the waiter and
// the thing it waits for are the same loop turn.
fn test_channel_fire_value_reaches_a_blocking_receive() {
	src := lib_sched +
		'[?let [= \$ch [?channel name="wall-tick" buffer=4]]\n' +
		'[= \$t [\$sched:after 100ms \$ch]]\n' +
		'[?try-receive from=\$ch timeout=5s]]\n'
	r := run_sched_program('recv', src)
	assert r.exit_code == 0, 'blocking receive failed: ${r.output}'
	assert r.output.contains('tick'), 'no [tick …] delivered: ${r.output}'
}

// 1358-d case 4 — the NO-FIRE control, and the reason the lane is honest: a
// pump that fired everything regardless of deadline would pass cases 2, 3 and 5
// and be completely wrong. A 60 s timer must still be `armed` after 100 ms.
fn test_a_far_timer_is_still_armed() {
	src := lib_sched +
		'[?let [= \$t [\$sched:after 60s [?fn [] :tick]]]\n' +
		'[= \$_ [?sleep 100ms]]\n' +
		'[\$sched:timer-state \$t]]\n'
	r := run_sched_program('far', src)
	assert r.exit_code == 0, 'far-timer run failed: ${r.output}'
	assert r.output.contains('armed'), 'a 60s timer fired early: ${r.output}'
	assert !r.output.contains('fired'), 'a 60s timer fired early: ${r.output}'
}

// 1358-d case 5 — `every` re-arms against the live clock. Lower bound only:
// three ticks inside 400 ms of a 50 ms period, where an idle box produces about
// eight. Each receive carries a timeout so a SHORTFALL answers a timeout error
// instead of hanging the lane.
fn test_every_re_arms_against_the_live_clock() {
	src := lib_sched +
		'[?let [= \$ch [?channel name="wall-every" buffer=64]]\n' +
		'[= \$t [\$sched:every 50ms \$ch]]\n' +
		'[= \$_ [?sleep 400ms]]\n' +
		'[seq [?try-receive from=\$ch timeout=2s] [?try-receive from=\$ch timeout=2s] ' +
		'[?try-receive from=\$ch timeout=2s]]]\n'
	r := run_sched_program('every', src)
	assert r.exit_code == 0, 'every run failed: ${r.output}'
	ticks := r.output.count('tick')
	assert ticks >= 3, 'expected at least 3 ticks in 400ms at 50ms, got ${ticks}: ${r.output}'
}

// 1358-d case 6 — CXER4970 finally has the negative fixture `sched.md`'s
// footnote 1 already CLAIMED it had. It did not: the code was unreachable,
// because its only raise site tested a field that was never anything but
// 'manual'. Under the production clock it is reachable, and reached here.
fn test_test_clock_advance_is_refused_under_wall() {
	r := run_sched_program('4970', lib_sched + '[\$sched:test-clock-advance 1s]\n')
	combined := r.output
	assert combined.contains('CXER4970'), 'expected CXER4970 under :wall, got: ${combined}'
}

// 1358-d case 7 — OWNERSHIP (RULED: 1358-a, binding 1). sched.md §2.1: the
// arming worker owns the handle and the callback is invoked on ITS loop. A
// `[?worker]` body is a real V thread sharing ProgramState, so a pump that
// drained the whole registry from any thread would apply this closure on the
// wrong thread — the second-evaluator entry the ruling refused.
//
// The assertion is the POSITIVE half: a timer armed inside the worker fires at
// the worker's OWN blocking receive. The negative half ("the main fiber does
// not fire it") is not asserted here on purpose — it is a race by construction,
// and a test that wins it by luck is worse than no test. It is held instead by
// the owner filter being the only path in `sch_earliest_due_for`.
fn test_a_worker_fires_its_own_timer() {
	src := lib_sched +
		'[?let [= \$w [?worker name="wall-w1" [body\n' +
		'[?let [= \$ch [?channel name="wall-w1-ch" buffer=4]]\n' +
		'[= \$t [\$sched:after 100ms \$ch]]\n' +
		'[= \$_ [?try-receive from=\$ch timeout=5s]]\n' +
		"'worker-fired']]]]\n" +
		'[?wait-for worker=\$w]]\n'
	r := run_sched_program('worker', src)
	assert r.exit_code == 0, 'worker run failed: ${r.output}'
	assert r.output.contains('worker-fired'), 'the worker never got its own tick: ${r.output}'
}

// The `--manual-clock` selector (RULED: 1358-b). Without it a developer running
// a fixture BODY by hand — the shape all 41 sched cases are written in — hits
// CXER4970 on the shipped binary, which is a real workflow regression and the
// reason the flag exists. Both halves: the mode flips, and the verb the mode
// gates works.
fn test_manual_clock_flag_selects_the_deterministic_clock() {
	r := run_sched_program_manual('mode', lib_sched + '[\$sched:clock-mode]\n')
	assert r.exit_code == 0, '--manual-clock run failed: ${r.output}'
	assert r.output.contains(':manual'), 'expected :manual, got: ${r.output}'

	src := lib_sched +
		'[?let [= \$ch [?channel name="man-tick" buffer=4]]\n' +
		'[= \$t [\$sched:after 10m \$ch]]\n' +
		'[= \$_ [\$sched:test-clock-advance 10m]]\n' +
		'[\$sched:timer-state \$t]]\n'
	m := run_sched_program_manual('advance', src)
	assert m.exit_code == 0, '--manual-clock advance failed: ${m.output}'
	assert m.output.contains('fired'), 'test-clock-advance did not fire under --manual-clock: ${m.output}'
	assert !m.output.contains('CXER4970'), 'CXER4970 raised under --manual-clock: ${m.output}'
}

// #1387 — a rearmed flow `deadline=` fires under the PRODUCTION clock.
//
// WHY THIS CASE IS HERE AND NOT IN flow.cxd. Every `:manual` flow fixture
// drives time with `[$sched:test-clock-advance …]`, which this lane's case 6
// shows is refused under `:wall`. So the whole deadline half of `flow` — the
// `reason=:deadline` transition and §4.8's pre-pivot path — was pinned ONLY
// against the test clock, and the header's own claim ("every flow `deadline=`
// … was inert") had no live witness for the restart shape.
//
// The program is flow-051's body (a crashed advancer's journal: a run parked
// `:running` on a `deadline=` construct plus its pending `[sched-intent …]`),
// with the fixture's `test-clock-advance` replaced by a REAL 300 ms
// `[?sleep]`. The persisted intent's deadline is an epoch instant already in
// the past, so under `:wall` the re-armed timer is due the moment `rearm`
// registers it and the sleep is the safepoint that pumps it.
//
// #1387 filed this as a wasm32 engine defect ("the sched worker that runs due
// timers cannot exist in the single-threaded bundle"). There is no such
// worker — firing happens on the arming fiber at a safepoint — and this case
// is the assertion that says so on the shipped binary.
//
// Lower-bound only, per the lane's discipline: the sleep may take longer than
// 300 ms and the assertion is that the deadline DID fire, never when.
fn test_a_rearmed_flow_deadline_fires_on_the_wall_clock() {
	src :=
		'[?lib \'cx-platform/flow\']\n' +
		'[?lib \'cx-platform/store\']\n' +
		'[?lib \'cx-platform/journal\']\n' +
		'[?lib \'cx-stdlib/sched\']\n' +
		'[?lib \'cx-stdlib/time\']\n' +
		'[?def inventory-release impure [effects] (\$sku=\'\') [released sku=\$sku]]\n' +
		'[?def inventory-reserve impure [effects] [compensates inventory-release] (\$sku=\'\') [reserved sku=\$sku]]\n' +
		'[?def orders-place impure [effects] (\$order=\'\') [placed order=\$order]]\n' +
		'[?let\n' +
		'[= \$doc [\$cx:parse """[flow name="dl"\n' +
		'  [args [order::string]]\n' +
		'  [step name="reserve" deadline=1d [do \'inventory/reserve\' [sku "88"]]]\n' +
		'  [step name="place" pivot=true [do \'orders/place\' [order \$args/order]]]]"""]]\n' +
		'[= \$s [\$store:open "mem://flow-restart-rearm"]]\n' +
		'[= \$j [\$journal:attach \$s "acme"]]\n' +
		'[= \$e [resolver\n' +
		'  [act name=\'inventory/reserve\' resolved=\'sha2-256:11\' compensates=\'inventory/release\' [fn \$inventory-reserve]]\n' +
		'  [act name=\'orders/place\' resolved=\'sha2-256:44\' [fn \$orders-place]]]]\n' +
		'[= \$stream "order:o-9"]\n' +
		'[= \$id [\$concat "flow:" [\$cx:hash [flow-run-id [flow [\$cx:hash \$doc]] [actor "did:key:z6Mk"] [nonce "n9"]]]]]\n' +
		'[= \$t0 [flow-transition run=\$id status=:started flow=[\$cx:hash \$doc] version=1 stream=\$stream\n' +
		'          actor="did:key:z6Mk" authority="cap:sha2-256:c1" [args [order "o-9"]]\n' +
		'          [step name="reserve"] [step name="place" pivot=true]]]\n' +
		'[= \$t1 [flow-transition run=\$id step="reserve" status=:running]]\n' +
		'[= \$am {actor: "did:key:z6Mk" authority: "cap:sha2-256:c1" stream: \$stream}]\n' +
		'[= \$s0 [\$journal:append \$j \$t0 \$am]]\n' +
		'[= \$s1 [\$journal:append \$j \$t1 \$am]]\n' +
		'[= \$intent [sched-intent [kind \'after\'] [name [\$concat \$id ":reserve:deadline"]]\n' +
		'             [deadline 86400000000000] [dur-ns 86400000000000]\n' +
		'             [mode \'fixed-delay\'] [on-missed \'fire-all\'] [status \'pending\']]]\n' +
		'[= \$s2 [\$journal:append \$j \$intent {actor: \'sched\' authority: \'sched/durable\'}]]\n' +
		'[= \$o {env: \$e flow: \$doc actor: "did:key:z6Mk" authority: "cap:sha2-256:c1" stream: \$stream}]\n' +
		'[= \$boot [\$flow:status \$j \$id {stream: \$stream}]]\n' +
		'[= \$rep [\$flow:rearm \$j \$o]]\n' +
		'[= \$tick [?sleep 300ms]]\n' +
		'[= \$after [\$flow:status \$j \$id {stream: \$stream}]]\n' +
		'  [probe [boot [?splice [?for [in \$st \$boot/step] [yield [row name=[\$string \$st@name] status=\$st@status]]]]]\n' +
		'         [report \$rep]\n' +
		'         [after-run \$after@status]\n' +
		'         [after [?splice [?for [in \$st \$after/step] [yield [row name=[\$string \$st@name] status=\$st@status [?attr [?if [\$exists \$st@reason] [then "reason"] [else ()]] \$st@reason]]]]]]]]\n'
	r := run_sched_program('flowdl', src)
	assert r.exit_code == 0, 'flow rearm run failed: ${r.output}'
	assert r.output.contains('rearmed=1'), 'rearm registered no timer: ${r.output}'
	assert r.output.contains('[after-run :compensated]'), 'the re-armed deadline never fired under :wall: ${r.output}'
	assert r.output.contains('reason=:deadline'), 'the step did not fail with reason=:deadline: ${r.output}'
	assert !r.output.contains('CXER4970'), 'CXER4970 raised on the production clock: ${r.output}'
}
