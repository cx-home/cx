module main

import os
import runtime
import time
import testenv

// native_par_pool_test.v — https://github.com/cx-home/cx-private/issues/2119
// S2 (par-pool-claim): native_par_run (ctx->par) started W threads at every
// [par] call and gave each an even share up front. A program making many
// calls (the mandelbrot port: 2,000 at 16,000) paid W thread starts each
// time, and an even split waits for its slowest share — a slow core, or one
// costly item. Now the workers are threads kept between calls, and they claim
// the items in small chunks from a shared counter. CX_NATIVE_PAR_POOL=0 is the
// off arm (every call as before). Three cases:
// (1) 252 [par] calls start at most W threads in all (the trace's
//     'cx-native: [par] thread started' lines; the off arm starts W a call);
// (2) a map whose first item costs 100 times each other item ends in about
//     that item's time: the worker that ran it took fewer than half a share,
//     and the run is faster than the even split's;
// (3) a [par] started inside a [par] worker (the pool is held by its caller)
//     runs on threads of its own and never waits on the pool — no program
//     generates that today, so code/native_par_pool_unit_test.v runs it (and
//     (2)'s time on sleeping items) through native_par_run directly.

const npp_calls_program = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?to-array [?map [\$range 1 [\$count \$u]] [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]] [par]]]]
[?def ata (\$u) [\$times [\$times \$u false] true]]
[?def run (\$n) [?loop [= \$r 0] [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [= \$v [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [?if [= \$r 65] [then [break [\$sum [?for [in \$x \$v] [yield \$x]]]]] [else [?let [= \$w [\$ata \$u]] [continue [+ \$r 1] [\$ata \$w] \$w]]]]]]
[?for [in \$n (N)] [yield [\$run \$n]]]'

const npp_skew_program = '[?def spin (\$k) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$k] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$idiv [* \$i 7] 3]]]]]]]
[?def heavy (\$n \$c) [?to-array [?map [\$range 1 \$n] [using [?fn (\$x) [\$spin [?if [= \$x 1] [then [* \$c 100]] [else \$c]]]]] [par]]]]
[?def run (\$n \$c) [?loop [= \$r 0] [= \$s 0] [?if [= \$r 3] [then [break \$s]] [else [continue [+ \$r 1] [+ \$s [\$sum [?for [in \$x [\$heavy \$n \$c]] [yield \$x]]]]]]]]]
[?for [in \$n (N)] [yield [\$run \$n C]]]'

// npp_run runs PROG under ENV, killed after 120 s (a pool waiting on itself
// would hang the test, not end it)
fn npp_run(env string, prog string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} perl -e \'alarm 120; exec @ARGV\' ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn npp_native_env(dir string) ?string {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return none // no C compiler: the native backend is off
	}
	return 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync'
}

fn npp_lines(r os.Result, prefix string) []string {
	return r.output.split_into_lines().filter(it.starts_with(prefix))
}

fn npp_answer(r os.Result) string {
	return r.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

fn npp_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx_npp_${name}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn test_many_par_calls_start_at_most_w_threads_in_all() {
	prog := npp_calls_program.replace('N)', '150)')
	walker := npp_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', prog)
	assert walker.exit_code == 0, walker.output
	dir := npp_dir('calls')
	defer {
		os.rmdir_all(dir) or {}
	}
	env := npp_native_env(dir) or { return }
	w := runtime.nr_cpus()
	r := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_TRACE=1', prog)
	assert r.exit_code == 0, r.output
	assert npp_answer(r) == walker.output.trim_space(), 'native ${r.output} vs walker ${walker.output}'
	calls := npp_lines(r, 'cx-native: native [par] loop, ').len
	started := npp_lines(r, 'cx-native: [par] thread started').len
	off := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_TRACE=1 CX_NATIVE_PAR_POOL=0', prog)
	assert off.exit_code == 0, off.output
	assert npp_answer(off) == walker.output.trim_space(), 'off arm ${off.output}'
	ostarted := npp_lines(off, 'cx-native: [par] thread started').len
	println('native_par_pool: ${calls} [par] calls, W=${w}: ${started} threads started (pool), ${ostarted} (CX_NATIVE_PAR_POOL=0)')
	assert calls >= 250, 'the [par] maps did not run as native loops 250 times: ${calls}'
	// the pool keeps its threads from the second call on (P1c,
	// CX_NATIVE_PAR_KEEP_FROM): the first call's W end with it
	assert started > 0 && started <= 2 * w, '${calls} calls started ${started} threads (W=${w})'
	k1 := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_TRACE=1 CX_NATIVE_PAR_KEEP_FROM=1', prog)
	assert k1.exit_code == 0, k1.output
	assert npp_answer(k1) == walker.output.trim_space(), 'CX_NATIVE_PAR_KEEP_FROM=1 ${k1.output}'
	kstarted := npp_lines(k1, 'cx-native: [par] thread started').len
	assert kstarted > 0 && kstarted <= w, '${calls} calls started ${kstarted} threads with CX_NATIVE_PAR_KEEP_FROM=1 (W=${w})'
	assert ostarted >= calls, 'the off arm starts its threads at every call: ${ostarted}'
}

fn test_a_costly_first_item_ends_in_about_its_own_time() {
	w := runtime.nr_cpus()
	if w < 4 {
		return
	}
	n := w * 100
	prog := npp_skew_program.replace('N)', '${n})').replace(' C]]', ' 2000000]]')
	small := npp_skew_program.replace('N)', '${n})').replace(' C]]', ' 20]]')
	walker := npp_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', small)
	assert walker.exit_code == 0, walker.output
	dir := npp_dir('skew')
	defer {
		os.rmdir_all(dir) or {}
	}
	env := npp_native_env(dir) or { return }
	s := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100', small)
	assert s.exit_code == 0 && npp_answer(s) == walker.output.trim_space(), 'native ${s.output} vs walker ${walker.output}'
	r := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_TRACE=1', prog)
	assert r.exit_code == 0, r.output
	assert npp_lines(r, 'cx-native: native [par] loop, ').len > 0, 'the map did not run as a native loop: ${r.output}'
	took := npp_lines(r, 'cx-native: [par] worker took ').map(it.all_after('took ').all_before(' ').int())
	println('native_par_pool: skewed map of ${n} items on ${w}: items a worker took ${took}')
	assert took.len > 0, 'no worker claimed its items (an even split): ${r.output}'
	mut least := n
	for t in took {
		if t < least {
			least = t
		}
	}
	assert least * 2 < n / w, 'the worker with the costly item took ${least} items, half a share is ${n / w / 2}'
	// time: best of two a side, the pool against the even split
	mut on := i64(1) << 40
	mut off := i64(1) << 40
	for _ in 0 .. 2 {
		t0 := time.now()
		a := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100', prog)
		t1 := time.now()
		b := npp_run('${env} CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_PAR_POOL=0', prog)
		t2 := time.now()
		assert a.exit_code == 0 && b.exit_code == 0 && npp_answer(a) == npp_answer(b), 'arms differ: ${a.output} / ${b.output}'
		if (t1 - t0).milliseconds() < on {
			on = (t1 - t0).milliseconds()
		}
		if (t2 - t1).milliseconds() < off {
			off = (t2 - t1).milliseconds()
		}
	}
	println('native_par_pool: skewed map ${on} ms (pool) vs ${off} ms (even split)')
	// the time is read, not asserted here (a loaded box's threads share their
	// cores): code/native_par_pool_unit_test.v asserts it by
	// counting the items that end while the slow one runs
}
