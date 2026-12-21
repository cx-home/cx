module code

// par_worker_env_test.v — https://github.com/cx-home/cx-examples/issues/249
// (mandelbrot 16000 interpreted on box-2, 28 [par] workers: peak 17.42 MB
// against Python 3.12's 13.52 MB = 1.288, bar 1.05; x3, examples-249o 11-28).
// A row rewritten to allocate nothing still read 13.33-13.39 MB against a
// bar of 14.20 (rows 7360-8000, kit of cx-core-code 6b49328f, x7), and vmmap
// at 28 workers against 1 put 3.15 MB of that in the collector's heap: each
// worker built its own env on its own thread — the root frame's map, a copy
// of the closures table, a frame pool — and so took its thread a span of
// every size class those touch before its step ran once. par_map builds each
// worker's env on the caller's thread; a worker whose step allocates nothing
// then allocates only what one call costs.

fn pwe_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	return (eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

// forty defs in scope: the closures table every worker's env copies
fn pwe_defs() string {
	mut s := "[?lib 'cx-stdlib/math' as=m]\n[?lib 'cx-stdlib/strings' as=str]\n"
	for i in 0 .. 40 {
		s += '[?def pwe-d${i} (\$x) [+ \$x ${i}]]\n'
	}
	return s
}

fn test_a_par_worker_allocates_no_env_of_its_own() {
	w0 := resolve_par_width(0, false) or { 1 }
	n := 64
	w := if w0 < n { w0 } else { n }
	prog := pwe_defs() +
		'[?def pwe-map (\$n) [\$count [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [* 2 \$i]]] [par]]]]]\n' +
		'[\$pwe-map ${n}]'
	// every thread's bytes less this thread's = the workers'
	g0 := gc_total_allocated()
	t0 := gc_thread_allocated()
	got := pwe_eval(prog)
	t1 := gc_thread_allocated()
	g1 := gc_total_allocated()
	assert got == '${n}', 'answered ${got}'
	workers := i64(g1 - g0) - i64(t1 - t0)
	per := workers / i64(w)
	eprintln('pwe: ${w} workers allocated ${workers} B, ${per} B a worker')
	assert per <= 2048, 'each of ${w} [par] workers allocated ${per} B on its own thread for a step that allocates nothing (bound 2,048): its env is built on the caller\'s thread'
}

fn test_a_par_worker_sees_the_callers_bindings_and_defs() {
	got := pwe_eval(pwe_defs() +
		'[?def pwe-sum (\$k) [\$sum [?to-array [?map [\$range 1 200] [using [?fn (\$i) [+ [\$pwe-d7 \$i] \$k]]] [par]]]]]\n' +
		'[\$pwe-sum 1000]')
	// sum(1..200) + 200 * 7 + 200 * 1000
	assert got == '221500', 'answered ${got}'
}
