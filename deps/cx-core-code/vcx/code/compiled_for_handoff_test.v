module code

import cx
import time

// compiled_for_handoff_test.v — https://github.com/cx-home/cx-examples/issues/249
// (mandelbrot 16000 interpreted, peak 17.42 MB against Python 3.12's 13.52 MB =
// 1.288 on box-2, bar 'peak memory within 5 %' = 14.20 MB; x3, examples-249o
// 11-28, raw STREAMS/state/measure/bin/examples-249o/rows-mb255.rc). A row of the
// bitmap is a comprehension of 2,000 items over a range. for_step sizes the
// yield buffer to the range, and exec_for_xb then copied it into the answer:
// the hand-off of cx-core-code#233 began at 4,096 items, and a buffer past
// fbuf_keep_max (256) is not kept past its run either, so the 2,000-item
// buffer went to the collector with a copy of itself beside it — two 48 KB
// arrays a row on each of 28 [par] workers (v-writer21's span map at a stop:
// 36-51 such arrays live for 28 workers), 121-133 collections over 640 rows
// against 72-81 with the buffer handed out (examples-249r, box-2,
// STREAMS/state/measure/bin/examples-249r/mid/).
//
// The count is deterministic: the same def called 10 and 110 times, the
// thread's allocated bytes compared.

// cfh_u names the program's defs afresh for this run (compiled_call_alloc_test's
// cca_u): a def an earlier process ran natively turns native at its first call.
fn cfh_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('fill', 'fill${u}').replace('walk', 'walk${u}')
}

fn cfh_alloc(k int, n int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cfh_u('[?def fill (\$n) [?let [= \$p [?for [in \$j [\$range 0 [- \$n 1]]] [yield [* \$j 2]]]] [+ [\$count \$p] [\$nth \$p 2]]]]\n' +
		'[?def walk (\$k \$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$k] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$fill \$n]]]]]]]\n' +
		'[\$walk ${k} ${n}]')
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space(), gc_thread_allocated() - a0
}

fn test_a_comprehension_over_a_range_past_the_kept_buffer_allocates_its_answer_once() {
	if compiled_off_skip(@FN) {
		return
	}
	n := 2000
	// one warm-up: the first eval's own one-time allocations
	cfh_alloc(2, n)
	small, a_small := cfh_alloc(10, n)
	big, a_big := cfh_alloc(110, n)
	assert small == '${10 * (n + 2)}', small
	assert big == '${110 * (n + 2)}', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	per := extra / 100
	one := u64(n) * u64(sizeof(cx.Node))
	// the answer's array once (2,000 items), and well under a second one
	assert per >= one / 2, 'a call allocated ${per} B: the comprehension built no ${n}-item answer (the row is not measured)'
	assert per < one * 3 / 2, 'a call of a def whose comprehension answers ${n} items allocated ${per} B (one answer array is ${one} B): the yield buffer and a copy of it'
}

fn test_a_handed_out_buffer_leaves_the_next_comprehension_its_own() {
	caps_set_all()
	effects_trace_disable()
	// two comprehensions at one depth in one run, each past the kept buffer: the
	// second must not write over the first's answer
	prog := cfh_u('[?def fill (\$n) [?let [= \$p [?for [in \$j [\$range 1 \$n]] [yield [* \$j 2]]]] [= \$q [?for [in \$j [\$range 1 \$n]] [yield [* \$j 3]]]] [+ [\$sum \$p] [\$sum \$q] [\$nth \$p 7] [\$nth \$q 7] [\$count \$p]]]]\n' +
		'[\$fill 1000]')
	got := (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
	// 2 * 500500 + 3 * 500500 + 14 + 21 + 1000
	assert got == '2503535', got
}
