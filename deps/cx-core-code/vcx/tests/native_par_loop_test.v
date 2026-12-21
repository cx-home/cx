module main

import os
import testenv

// native_par_loop_test.v — a native [?to-array [?map SOURCE [using [?fn ($x)
// BODY]] [par]]] over more than the [par] bound (CX_NATIVE_MAP_PAR_MIN) runs
// as a native parallel loop: workers in the generated C, each over a part of
// the items in an arena of its own, the answers written straight into the
// caller's array (cx-private#1934). It ran through the evaluator's par_map:
// spectral-norm's vector was converted to nodes per call, back to native per
// worker (the lambda's free name, a 'free cache' conversion each time, the
// vector being new every round), and the answers came back as nodes — about
// 2.3 MB of collected bytes per call at N=5500, 99 MB over the run with
// collection held, against 9.4 MB at N=1000 under the bound. Here
// spectral-norm's ten rounds run in one native call with the bound lowered to
// 100: the answer is the walker's, the map runs as the native loop with no
// vector converted, and the process's peak memory with collection held does
// not grow with N past the arrays themselves.

const native_par_loop_program = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?to-array [?map [\$range 1 [\$count \$u]] [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]] [par]]]]
[?def ata (\$u) [\$times [\$times \$u false] true]]
[?def run (\$n) [?loop [= \$r 0] [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [= \$v [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [?if [= \$r 10] [then [break [\$sum [?for [in \$x \$v] [yield \$x]]]]] [else [?let [= \$w [\$ata \$u]] [continue [+ \$r 1] [\$ata \$w] \$w]]]]]]
[?for [in \$n (1, 1, 1, N)] [yield [\$run \$n]]]'

fn npl_run(env string, n int) os.Result {
	cx := testenv.cx_bin()
	prog := native_par_loop_program.replace('N)', '${n})')
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

// npl_peak_mb: the process's peak resident memory (MB) under /usr/bin/time,
// -1 where the system's time does not say
fn npl_peak_mb(env string, n int) f64 {
	cx := testenv.cx_bin()
	prog := native_par_loop_program.replace('N)', '${n})')
	flag := if os.user_os() == 'macos' { '-l' } else { '-v' }
	r := os.execute('${env} /usr/bin/time ${flag} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	if r.exit_code != 0 {
		return -1
	}
	for l in r.output.split_into_lines() {
		if l.contains('maximum resident set size') {
			return l.trim_space().all_before(' ').f64() / 1048576.0
		}
		if l.contains('Maximum resident set size') {
			return l.all_after_last(' ').f64() / 1024.0
		}
	}
	return -1
}

fn test_a_par_map_above_the_bound_runs_as_a_native_parallel_loop() {
	walker := npl_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', 150)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_npl_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_MAP_PAR_MIN=100'
	r := npl_run('${env} CX_NATIVE_TRACE=1', 150)
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${r.output} vs walker ${walker.output}'
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively: ${r.output}'
	assert !r.output.contains('cx-native: bail'), 'bailed: ${r.output}'
	assert lines.filter(it.starts_with('cx-native: native [par] loop, ')).len > 0, 'the [par] map did not run as a native loop: ${r.output}'
	conv := lines.filter(it.starts_with('cx-native: free cache'))
	assert conv.len == 0, 'the [par] map converted its vector per call: ${conv.len} conversions'
	// memory: with collection held, the peak does not grow with N past the
	// arrays (the par_map's conversions held about 400 bytes per item per call)
	held := '${env} VGC_NEXT_GC_MB=512'
	lo := npl_peak_mb(held, 300)
	hi := npl_peak_mb(held, 1200)
	if lo < 0 || hi < 0 {
		return // no peak reading on this system
	}
	assert hi - lo < 6.0, 'peak memory grew with N: ${lo:.2f} MB at 300, ${hi:.2f} MB at 1200'
}

// The evaluator's par_map, still the native parallel loop's fallback (here
// forced with CX_NATIVE_PAR_LOOP=0), answers the walker's inside a native
// [?loop] too. Its vector went to the evaluator as the node the native array
// had been converted from (the call's given nodes, by native address); the
// loop's [continue] gives the steps' arena back, a later array took the same
// address, and the stale node was handed over: 7.05e1 here against the
// walker's 4.85e4 (core main, N=150 with the bound at 100).
fn test_the_par_map_fallback_inside_a_native_loop_answers_the_walkers() {
	walker := npl_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', 150)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_nplf_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	r := npl_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_MAP_PAR_MIN=100 CX_NATIVE_PAR_LOOP=0 CX_NATIVE_TRACE=1',
		150)
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively: ${r.output}'
	assert lines.filter(it.starts_with('cx-native: native [par] loop, ')).len == 0, 'the knob did not keep the par_map'
	got := lines.filter(!it.starts_with('cx-')).join('\n')
	assert got == walker.output.trim_space(), 'native ${got} vs walker ${walker.output.trim_space()}'
}
