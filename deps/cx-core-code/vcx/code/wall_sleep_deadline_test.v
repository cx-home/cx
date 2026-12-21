@[has_globals]
module code

import cx
import time

// wall_sleep_deadline_test.v — cx-core-code#428: a native wall-clock
// [?sleep DUR] slept in 50 ms slices and counted the slices, not the wall
// (remaining_ms -= step_ms after each time.sleep). On a loaded box every slice
// overran and the sleep grew by the sum of the overruns: [?sleep 2s] took 4.9 s
// on box-2 at load1 ~19, past cx-platform-fabric#26's 10 s receive. The sleep now
// runs toward a monotonic deadline. g_wall_sleep_slice_hold_ns holds every slice
// off, as load does.

// ws428_sleep_ms times the eval of one wall-clock [?sleep DUR] (the parse and
// the env before the clock starts), with the clock granted (a clock-less sleep
// is mock-only).
fn ws428_sleep_ms(dur string) (i64, string) {
	saved := caps_snapshot()
	caps_set_all()
	defer {
		caps_restore(saved)
	}
	prog := cx.parse_program('[?sleep ${dur}]') or { return 0, 'PARSE-THREW: ${err.msg()}' }
	mut env := new_env()
	sw := time.new_stopwatch()
	r := eval(prog.body, mut env) or { return sw.elapsed().milliseconds(), 'THREW: ${err.msg()}' }
	ms := sw.elapsed().milliseconds()
	return ms, render_canonical(force_lazy_result(r, mut env))
}

// ws428_slack_ms is this box's own overshoot of one raw 50 ms time.sleep, the
// most of five: a sleep toward a deadline overruns it by its last slice's
// overshoot, which no loop can take back (box-2 under a seat reads 50-200 ms of
// timer slack a slice; box-p ~5 ms). The bounds below are the issue's on a box
// with no slack, plus twice that slack (it varies slice to slice).
fn ws428_slack_ms() i64 {
	mut worst := i64(0)
	for _ in 0 .. 5 {
		sw := time.new_stopwatch()
		time.sleep(50 * time.millisecond)
		over := sw.elapsed().milliseconds() - 50
		if over > worst {
			worst = over
		}
	}
	return 2 * worst
}

fn test_a_one_second_sleep_with_every_slice_held_ends_on_the_wall() {
	slack := ws428_slack_ms()
	g_wall_sleep_slice_hold_ns = i64(30 * time.millisecond)
	ms, got := ws428_sleep_ms('1s')
	g_wall_sleep_slice_hold_ns = 0
	eprintln('ws428 [?sleep 1s] every slice held 30 ms: ${ms} ms (box slack ${slack} ms)')
	assert got.contains('ok'), got
	assert ms >= 1000, 'slept ${ms} ms, under its 1,000 ms'
	assert ms <= 1100 + slack, 'slept ${ms} ms with every slice held 30 ms (bar 1,000-1,100 ms; box slack ${slack} ms)'
}

fn test_a_sleep_shorter_than_one_slice_with_the_slice_held_ends_on_the_wall() {
	slack := ws428_slack_ms()
	g_wall_sleep_slice_hold_ns = i64(30 * time.millisecond)
	ms, got := ws428_sleep_ms('20ms')
	g_wall_sleep_slice_hold_ns = 0
	assert got.contains('ok'), got
	assert ms >= 20, 'slept ${ms} ms, under its 20 ms'
	assert ms <= 80 + slack, 'slept ${ms} ms (box slack ${slack} ms)'
}

fn test_a_half_second_sleep_with_no_hold_ends_on_the_wall() {
	slack := ws428_slack_ms()
	ms, got := ws428_sleep_ms('500ms')
	assert got.contains('ok'), got
	assert ms >= 500, 'slept ${ms} ms, under its 500 ms'
	assert ms <= 600 + slack, 'slept ${ms} ms (no hold; box slack ${slack} ms)'
}

// A negative DURATION takes no slice and answers at once, as the slice-counting loop did
// (`for remaining_ms > 0` never ran): the deadline loop made its deadline from the u64 of a
// negative count and never returned (https://github.com/cx-home/cx-core-code/issues/428, the
// judge's read of 12882ad4d). A regression here does not fail an assert: the file does not end.
fn test_a_negative_duration_answers_at_once() {
	slack := ws428_slack_ms()
	ms, got := ws428_sleep_ms('-1s')
	assert got.contains('ok'), got
	assert ms <= 50 + slack, 'a negative sleep took ${ms} ms (box slack ${slack} ms)'
	ms0, got0 := ws428_sleep_ms('0s')
	assert got0.contains('ok'), got0
	assert ms0 <= 50 + slack, 'a zero sleep took ${ms0} ms (box slack ${slack} ms)'
}
