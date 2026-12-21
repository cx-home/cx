module code

import runtime

// par_default_width_test.v — https://github.com/cx-home/cx-examples/issues/249
// (binary-trees 21 interpreted: time 1.075 of Python 3.12 on box-2, 1.30 on
// box-p, bar "time within 2 %"; x3, interp-tier-m 11-27, cx-core-code 5a2dca18,
// raw STREAMS/state/measure/bin/interp-tier/v297m/rd-cp1.rc). The program maps
// nine equal depth lines under a bare `[par]`; the bare `[par]` ran four
// workers on every box (min(4, ncpu)), so nine lines took three rounds on 18
// and 28 cores alike (box-p INFO x2, v297m/p9.rc: `[par]` 36.8-37.2 s,
// `[par 9]` 16.5-16.7 s, Python 28.15 s). A `[par]` that names no width takes
// its workers from the box, as `[par max]` does; `[par N]` still names one.

fn pdw_box() int {
	n := runtime.nr_cpus()
	return if n < 1 { 1 } else { n }
}

fn test_a_bare_par_takes_its_workers_from_the_box() {
	assert par_default_width() == pdw_box(), 'a bare [par] runs ${par_default_width()} workers on a box of ${pdw_box()} cores'
}

fn test_a_bare_par_and_par_max_resolve_to_one_width() {
	bare := resolve_par_width(0, false) or { -1 }
	max := resolve_par_width(0, true) or { -2 }
	assert bare == max, 'bare [par] resolved to ${bare}, [par max] to ${max}'
}

fn test_a_named_width_stays_the_named_width() {
	for w in [1, 2, 3, 7] {
		got := resolve_par_width(w, false) or { -1 }
		assert got == w, '[par ${w}] resolved to ${got}'
	}
}
