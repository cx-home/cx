module main

import os
import testenv

// native_array_put_test.v — [$array:put A I V] runs native (array.md §3: a
// new array, A's items with V at position I; §4: I outside 1..size is the
// CXER0100 refusal). n-body's pair loop (cx-private#1934, NBODY-1) puts the
// two pulled bodies into the step's array, so a def that puts runs native
// end to end, and a put outside the array answers what the walker answers.
// walker == native.

const native_put_program = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]] [= \$d [- \$a.x \$b.x]]
  [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [- \$a.v [* \$d \$b.m]], m: \$a.m}] \$p.j {x: \$b.x, v: [+ \$b.v [* \$d \$a.m]], m: \$b.m}]]]
[?def step (\$bs \$pairs) [?for-array [in \$b [?reduce \$pairs [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]]] [yield {x: [+ \$b.x [* 0.01e0 \$b.v]], v: \$b.v, m: \$b.m}]]]
[?def run (\$n) [?let [= \$bs [{x: 0.0e0, v: 0.0e0, m: 1.0e0}, {x: 1.0e0, v: 0.5e0, m: 0.5e0}, {x: 2.0e0, v: -0.25e0, m: 0.25e0}]]
                     [= \$pairs [?for-array [in (\$i, \$a) [?enumerate \$bs]] [in (\$j, \$b) [?enumerate \$bs]] [where [< \$i \$j]] [yield {i: \$i, j: \$j}]]]
  [?let [= \$end [?loop [= \$k 0] [= \$s \$bs] [?if [= \$k \$n] [then [break \$s]] [else [continue [+ \$k 1] [\$step \$s \$pairs]]]]]]
    (\$end, [\$step \$bs \$pairs], \$bs)]]]
[?def ints (\$a \$i) [\$array:put \$a \$i 9]]
([\$run 2000], [\$ints [1, 2, 3] 1], [\$ints [1, 2, 3] 3])'

// a put at position 4 of three items: the refusal, from the walker after the native run leaves
const native_put_outside = '[?lib \'cx-stdlib/array\' as=array]
[?def ints (\$a \$i) [\$array:put \$a \$i 9]]
[\$ints [1, 2, 3] 4]'

fn nput_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn nput_dir() string {
	dir := os.join_path(os.temp_dir(), 'cx_nput_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn test_a_def_that_puts_runs_native_and_answers_the_walkers_array() {
	walker := nput_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_put_program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('[9, 2, 3]') && walker.output.contains('[1, 2, 9]'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := nput_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nput_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', native_put_program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ') && it.contains('cx-native/')).len > 0, 'no def was built: ${native.output}'
	left := lines.filter(it.starts_with('cx-native: call_d pull') || it.starts_with('cx-native: refused')
		|| it.starts_with('cx-native: bail'))
	assert left.len == 0, 'a put left the native run: ${left}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

fn test_a_put_outside_the_array_is_the_walkers_refusal() {
	walker := nput_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_put_outside)
	assert walker.output.contains('CXER0100'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := nput_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nput_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', native_put_outside)
	assert native.exit_code == walker.exit_code, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

// a warmed def's tail call of a stdlib def that has a tree: the walker loops
// into the callee after the caller's frame is left, so the refusal carries the
// caller's call position (DESIGN-413 P3, c4d1b9abe). A tail call the tree takes
// (tco_tree_takes, 0d4cafa18) is an ordinary call made at that same position:
// on 4ae628ade the default tier answered at='2:20' (the put inside ints)
// against the walker's at='3:82'
// (https://github.com/cx-home/cx-private/issues/2181)
const native_put_outside_warm = '[?lib \'cx-stdlib/array\' as=array]
[?def ints (\$a \$i) [\$array:put \$a \$i 9]]
[?let [= \$w [\$count [?for [in \$k [\$range 1 3000]] [yield [\$ints [1, 2, 3] 2]]]]] [\$ints [1, 2, 3] 4]]'

// the same tail call under an [?if] of the def's body: the position is the
// body's entry (the call of ints), not the [?if]'s
const native_put_outside_warm_if = '[?lib \'cx-stdlib/array\' as=array]
[?def ints (\$a \$i)
  [?if [> \$i 0] [then [\$array:put \$a \$i 9]] [else \$a]]]
[?let [= \$w [\$count [?for [in \$k [\$range 1 3000]] [yield [\$ints [1, 2, 3] 2]]]]] [\$ints [1, 2, 3] 4]]'

fn nput_every_tier(program string, at string) {
	walker := nput_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	assert walker.output.contains("at='${at}'"), walker.output
	tree := nput_run('CX_NATIVE=0', program)
	assert tree.output.trim_space() == walker.output.trim_space(), 'tree ${tree.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	for mode in ['1', 'sync'] {
		dir := nput_dir()
		native := nput_run('HOME=${os.quoted_path(dir)} CX_NATIVE=${mode}', program)
		os.rmdir_all(dir) or {}
		assert native.exit_code == walker.exit_code, native.output
		assert native.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'CX_NATIVE=${mode} ${native.output} vs walker ${walker.output}'
	}
}

fn test_a_warmed_tail_put_outside_the_array_answers_the_walkers_position_on_every_tier() {
	nput_every_tier(native_put_outside_warm, '3:82')
	nput_every_tier(native_put_outside_warm_if, '4:82')
}
