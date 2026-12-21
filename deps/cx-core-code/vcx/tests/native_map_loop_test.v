module main

import os
import testenv

// native_map_loop_test.v — a native [?to-array [?map SOURCE [using [?fn ($x)
// BODY]] [par]?]] runs as the loop [?for-array [in $x SOURCE] [yield BODY]]
// (cx-core-code#169, spectral-norm's run memory): the same items in source
// order. The map ran through the evaluator (par_map with [par], the lazy
// iterator without), each item a native call of the lambda with the vector
// it captures converted per call and worker, the answers nodes. A lambda of
// other than one parameter, or a body the native subset does not take (a
// yielded sequence), leaves the map to the compiled tree as before. walker
// == native in every case.

// spectral-norm's times, with [par] (each program calls its def past the
// sync mode's hot count, 2, so the native run takes it)
const nmap_par = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?to-array [?map [\$range 1 [\$count \$u]]
  [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]] [par]]]]
[?def run (\$n) [?let [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [\$times [\$times \$u false] true]]]
[?for [in \$k (1, 2, 3, 4, 5)] [yield [\$sum [\$run 200]]]]'

// the same map without [par], over an int range, ints out: the compiled tree
// bails on the lazy map's [?to-array] before the def is hot, so the def never
// reaches the native backend (the answer is the walker's either way)
const nmap_lazy = '[?def sq (\$n \$k) [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) [+ [* \$i \$i] \$k]]]]]]
[?for [in \$n (1, 5, 50, 7, 9, 11)] [yield [\$sq \$n 3]]]'

// a body yielding a pair: the map stays the compiled tree's
const nmap_pair = '[?def pairs (\$n) [?to-array [?map [\$range 1 \$n] [using [?fn (\$i) (\$i, [* 2 \$i])]] [par]]]]
[?for [in \$n (2, 3, 4, 5, 6)] [yield [\$pairs \$n]]]'

// spectral-norm's times again, over a source longer than the [par] bound
// (CX_NATIVE_MAP_PAR_MIN, lowered here from its 3000): a [par] map whose
// body loops runs the evaluator's par_map (its workers) above the bound and
// the native loop at or below it — the program's run 30 and run 200 (the
// serial loop lost to the workers past ~3000 items: box-p-snn, N 5500 900.6
// vs 628.4 ms)
const nmap_par_big = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?to-array [?map [\$range 1 [\$count \$u]]
  [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]] [par]]]]
[?def run (\$n) [?let [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [\$times [\$times \$u false] true]]]
[?for [in \$k (30, 30, 30, 200, 200, 30, 200)] [yield [\$sum [\$run \$k]]]]'

fn nmap_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

// nmap_check runs PROGRAM on the walker and native: native answers the
// walker's text and a map ran as a native loop exactly when LOOP
fn nmap_check(dir string, program string, loop bool) {
	walker := nmap_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	assert walker.exit_code == 0, walker.output
	native := nmap_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	got := lines.filter(it == 'cx-native: map as a loop').len > 0
	assert got == loop, 'map as a loop ${got}, expected ${loop}: ${native.output}'
	if loop {
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
		assert !native.output.contains('through the evaluator'), 'a call went through the evaluator: ${native.output}'
	}
}

fn test_a_native_to_array_of_a_map_runs_as_a_loop() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nmap_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nmap_check(dir, nmap_par, true)
	nmap_check(dir, nmap_lazy, false)
	nmap_check(dir, nmap_pair, false)
}

fn test_a_par_map_whose_body_loops_keeps_its_workers_above_the_bound() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_nmapb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	walker := nmap_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', nmap_par_big)
	assert walker.exit_code == 0, walker.output
	native := nmap_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_MAP_PAR_MIN=100',
		nmap_par_big)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert lines.filter(it == 'cx-native: map as a loop, [par] above 100 items').len > 0, native.output
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
}
