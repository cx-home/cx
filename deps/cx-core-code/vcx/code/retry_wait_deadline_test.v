@[has_globals]
module code

import cx
import time

// retry_wait_deadline_test.v — cx-core-code#437: the wait between two
// [?retry] attempts (retry_wait) slept in 50 ms slices and counted the slices,
// not the wall, after #428 had moved [?sleep] to a deadline. When every slice
// overran (a seat-launched tree's background-tier timer coalescing on box-2),
// a 2 s delay took ~5.5 s and cx-platform-connector#70's pace walk read 11.7 s
// against its 4.0-6.5 s (TRAIN 509). The wait now runs toward a monotonic
// deadline. g_wall_sleep_slice_hold_ns holds every slice off, as load does.

// rw437_retry_ms times the eval of one [?retry max=2 delay=DUR] over a body
// that always errs: two attempts, ONE wait between them.
fn rw437_retry_ms(dur string) (i64, string) {
	saved := caps_snapshot()
	caps_set_all()
	defer {
		caps_restore(saved)
	}
	prog := cx.parse_program('[?retry max=2 delay=${dur} backoff=constant jitter=none [?test-always-err]]') or {
		return 0, 'PARSE-THREW: ${err.msg()}'
	}
	mut env := new_env()
	sw := time.new_stopwatch()
	r := eval(prog.body, mut env) or { return sw.elapsed().milliseconds(), 'THREW: ${err.msg()}' }
	ms := sw.elapsed().milliseconds()
	return ms, render_canonical(force_lazy_result(r, mut env))
}

// rw437_slack_ms is this box's own overshoot of one raw 50 ms time.sleep, the
// most of five, doubled — wall_sleep_deadline_test.v's ws428_slack_ms: a wait
// toward a deadline overruns it by its last slice's overshoot, which no loop
// can take back.
fn rw437_slack_ms() i64 {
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

fn test_a_one_second_retry_backoff_with_every_slice_held_ends_on_the_wall() {
	slack := rw437_slack_ms()
	g_wall_sleep_slice_hold_ns = i64(30 * time.millisecond)
	ms, got := rw437_retry_ms('1s')
	g_wall_sleep_slice_hold_ns = 0
	eprintln('rw437 [?retry max=2 delay=1s] every slice held 30 ms: ${ms} ms (box slack ${slack} ms): ${got}')
	assert got.contains('err'), 'the always-err body answers its err after the second attempt: ${got}'
	assert ms >= 1000, 'waited ${ms} ms, under its 1,000 ms delay'
	assert ms <= 1100 + slack, 'waited ${ms} ms with every slice held 30 ms (bar 1,000-1,100 ms; box slack ${slack} ms)'
}

fn test_a_retry_backoff_shorter_than_one_slice_with_the_slice_held_ends_on_the_wall() {
	slack := rw437_slack_ms()
	g_wall_sleep_slice_hold_ns = i64(30 * time.millisecond)
	ms, got := rw437_retry_ms('20ms')
	g_wall_sleep_slice_hold_ns = 0
	assert got.contains('err'), got
	assert ms >= 20, 'waited ${ms} ms, under its 20 ms delay'
	assert ms <= 80 + slack, 'waited ${ms} ms (box slack ${slack} ms)'
}

fn test_a_half_second_retry_backoff_with_no_hold_ends_on_the_wall() {
	slack := rw437_slack_ms()
	ms, got := rw437_retry_ms('500ms')
	assert got.contains('err'), got
	assert ms >= 500, 'waited ${ms} ms, under its 500 ms delay'
	assert ms <= 600 + slack, 'waited ${ms} ms (no hold; box slack ${slack} ms)'
}
