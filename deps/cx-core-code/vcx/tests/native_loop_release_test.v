module main

import os
import testenv

// native_loop_release_test.v — a native [?loop] gives back, at each
// [continue], what its step allocated (cx-private#1934): the loop names are
// the only values one step hands the next (code.md §8.15), so their new
// values are copied past a release of the step's allocations. n-body's main
// built a new bodies array every step; its 500,000 steps outgrew the call's
// arena, the native run bailed and the whole call ran again on the compiled
// tree. Here each step builds a 64-record array (about 2 KB), and 200,000
// steps (about 400 MB unreleased) run native to the end with no bail.
// walker == native.

const native_loop_release_program = '[?def step (\$bs) [?for-array [in \$b \$bs] [yield {v: [+ \$b.v 1]}]]]
[?def run (\$n \$w) [?loop [= \$k 0] [= \$bs [?for-array [in \$i [\$range 1 \$w]] [yield {v: 0}]]] [?if [= \$k \$n] [then [break [\$sum [?for [in \$b \$bs] [yield \$b.v]]]]] [else [continue [+ \$k 1] [\$step \$bs]]]]]]
[?for [in \$n (1, 1, 1, N)] [yield [\$run \$n 64]]]'

fn nlr_run(env string, n int) os.Result {
	cx := testenv.cx_bin()
	prog := native_loop_release_program.replace('N)', '${n})')
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn test_a_native_loop_releases_each_steps_allocations() {
	walker := nlr_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', 3000)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nlr_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	small := nlr_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', 3000)
	assert small.exit_code == 0, small.output
	assert small.output.split_into_lines().filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively: ${small.output}'
	assert small.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${small.output} vs walker ${walker.output}'
	big := nlr_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', 200000)
	assert big.exit_code == 0, big.output
	// 64 records, each counted up once per step: 64 * 200,000
	assert big.output.contains('12800000'), big.output
	assert !big.output.contains('cx-native: bail'), 'the loop outgrew the arena and bailed: ${big.output}'
}

// A step's allocations are given back once they have gathered to half a
// chunk, not at every [continue], so a loop name may hand on a value an
// earlier step built (here $prev is the step before's $bs) across steps
// whose garbage still sits in the arena: every loop value is copied whole at
// the release, so the answer is the walker's, and 100,000 steps (about
// 200 MB of step garbage) still run native to the end with no bail.
const native_loop_shared_program = '[?def step (\$bs) [?for-array [in \$b \$bs] [yield {v: [+ \$b.v 1]}]]]
[?def run (\$n \$w) [?loop [= \$k 0] [= \$bs [?for-array [in \$i [\$range 1 \$w]] [yield {v: 0}]]] [= \$prev [?for-array [in \$i [\$range 1 \$w]] [yield {v: 0}]]] [?if [= \$k \$n] [then [break [+ [\$sum [?for [in \$b \$bs] [yield \$b.v]]] [\$sum [?for [in \$b \$prev] [yield \$b.v]]]]]] [else [continue [+ \$k 1] [\$step \$bs] \$bs]]]]]
[?for [in \$n (1, 2, 7, N)] [yield [\$run \$n 64]]]'

fn nls_run(env string, n int) os.Result {
	cx := testenv.cx_bin()
	prog := native_loop_shared_program.replace('N)', '${n})')
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn test_a_loop_value_an_earlier_step_built_survives_the_delayed_release() {
	walker := nls_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', 3000)
	assert walker.exit_code == 0, walker.output
	// $bs counts 64 * n, $prev 64 * (n - 1): 64, 192, 832, 383936
	assert walker.output.contains('383936'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nls_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	small := nls_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', 3000)
	assert small.exit_code == 0, small.output
	assert small.output.split_into_lines().filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively: ${small.output}'
	assert small.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${small.output} vs walker ${walker.output}'
	big := nls_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', 100000)
	assert big.exit_code == 0, big.output
	// 64 * (2 * 100,000 - 1)
	assert big.output.contains('12799936'), big.output
	assert !big.output.contains('cx-native: bail'), 'the loop outgrew the arena and bailed: ${big.output}'
}
