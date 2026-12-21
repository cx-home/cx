module main

import os
import testenv

// native_reduce_owned_test.v — a native [?reduce] owns its accumulator when
// the step provably hands nothing else on (code.md §8.10.6: the step's
// answer is the next accumulator; cx-private#1934 lever 4): the init is
// copied once, and the step's [$array:put] over the accumulator writes the
// fold's own array in place instead of copying it (array.md §3 still holds
// for the caller: its init array is as it was). n-body's pull puts the
// pair's two bodies into the step's array ten times a step. A step that
// reads the accumulator after the put, or answers an item on one path, runs
// the fold plain (the copy at every put). walker == native in every case.

// owned: pull's two gets, then the nested put over the accumulator
const nro_pull = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]] [= \$d [- \$a.x \$b.x]]
  [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [- \$a.v [* \$d \$b.m]], m: \$a.m}] \$p.j {x: \$b.x, v: [+ \$b.v [* \$d \$a.m]], m: \$b.m}]]]
[?def step (\$bs \$pairs) [?for-array [in \$b [?reduce \$pairs [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]]] [yield {x: [+ \$b.x [* 0.01e0 \$b.v]], v: \$b.v, m: \$b.m}]]]
[?def run (\$n) [?let [= \$bs [{x: 0.0e0, v: 0.0e0, m: 1.0e0}, {x: 1.0e0, v: 0.5e0, m: 0.5e0}, {x: 2.0e0, v: -0.25e0, m: 0.25e0}]]
                     [= \$pairs [?for-array [in (\$i, \$a) [?enumerate \$bs]] [in (\$j, \$b) [?enumerate \$bs]] [where [< \$i \$j]] [yield {i: \$i, j: \$j}]]]
  [?let [= \$end [?loop [= \$k 0] [= \$s \$bs] [?if [= \$k \$n] [then [break \$s]] [else [continue [+ \$k 1] [\$step \$s \$pairs]]]]]]
    (\$end, [\$step \$bs \$pairs], \$bs)]]]
[\$run 2000]'

// owned: the init array answered beside the fold is as it was
const nro_init = '[?lib \'cx-stdlib/array\' as=array]
[?def fold (\$init) ([?reduce [1, 2] [using [?fn (\$a \$x) [\$array:put \$a \$x 0]]] [init \$init]], \$init)]
[?for [in \$i (1, 2, 3, 4, 5, 6)] [yield [\$fold [1, 2, 3]]]]'

// plain: the put\'s value reads the accumulator after the inner put
const nro_after = '[?lib \'cx-stdlib/array\' as=array]
[?def tail (\$acc \$x) [\$array:put [\$array:put \$acc 1 \$x] 2 [\$array:get \$acc 1]]]
[?def fold (\$xs) [?reduce \$xs [using [?fn (\$a \$x) [\$tail \$a \$x]]] [init [0, 0, 0]]]]
[?for [in \$i (1, 2, 3, 4, 5, 6)] [yield [\$fold [5, 6, 7]]]]'

// plain: one path answers the item, so the next accumulator would be the source\'s
const nro_item = '[?lib \'cx-stdlib/array\' as=array]
[?def pick (\$acc \$x) [?if [= [\$array:get \$x 1] 7] [then \$x] [else [\$array:put \$acc 1 9]]]]
[?def fold (\$xs) ([?reduce \$xs [using [?fn (\$a \$x) [\$pick \$a \$x]]] [init [1, 1]]], \$xs)]
[?for [in \$i (1, 2, 3, 4, 5, 6)] [yield [\$fold [[7, 7], [8, 8]]]]]'

fn nro_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

// nro_check runs PROGRAM on the walker and native; native answers the
// walker's text, ran, and the fold is owned exactly when OWNED
fn nro_check(dir string, program string, owned bool, expect string) {
	walker := nro_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains(expect), walker.output
	native := nro_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
	assert !native.output.contains('cx-native: bail'), 'a native run bailed: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	got := lines.filter(it == 'cx-native: reduce owned').len > 0
	assert got == owned, 'owned ${got}, expected ${owned}: ${native.output}'
}

fn test_a_fold_owns_its_accumulator_only_when_the_step_hands_nothing_else_on() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nro_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// the init array is as it was after 2000 steps of in-place puts
	nro_check(dir, nro_pull, true, '{x: 2.0e0, v: -2.5e-1, m: 2.5e-1}])')
	nro_check(dir, nro_init, true, '[1, 2, 3]')
	// the value of the outer put reads the original accumulator: [7, 6, 0], not [7, 7, 0]
	nro_check(dir, nro_after, false, '[7, 6, 0]')
	// the source\'s first item is as it was: [7, 7], not [9, 7]
	nro_check(dir, nro_item, false, '[[7, 7], [8, 8]]')
}
