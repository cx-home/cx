module main

import os
import testenv

// native_sum_fold_test.v — a native [$sum [?for … [yield E]]] folds the
// yields as the loop makes them (cx-core-code#169, spectral-norm's run
// memory): the comprehension's collection was built only to be summed, so a
// row of spectral-norm's product built an array of N floats and the run's
// arena held every row's (a [?for-array] of 1000 rows: ~16 MB). A float
// yield folds from 0 with +=, an int yield with a checked add (an overflow
// leaves the run to the walker, as the sum arm's), in the order the sum arm
// folds the collection; a bounded comprehension ([take N]) and a yield of any
// other shape are collected and summed as before. walker == native in every
// case.

// spectral-norm's row: a float sum over ($j, $uj) of the vector, a row a time
// (each program calls its def past the sync mode's hot count, 2)
const nsum_rows = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?for-array [in \$i [\$range 1 [\$count \$u]]]
  [yield [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]]]
[?def run (\$n) [?let [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [\$times [\$times \$u false] true]]]
[?for [in \$k (1, 2, 3, 4, 5)] [yield [\$sum [\$run 300]]]]'

// an int sum with a [where], over a range
const nsum_int = '[?def f (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [where [= [\$mod \$i 3] 0]] [yield [* \$i \$i]]]]]
[?for [in \$k (10, 100, 1000, 7, 70, 700)] [yield [\$f \$k]]]'

// an int sum past the i64: the walker's answer, its overflow error (native leaves the run)
const nsum_over = '[?def f (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield 4611686018427387904]]]]
[?for [in \$k (1, 1, 1, 1, 2, 3)] [yield [\$f \$k]]]'

fn nsum_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

// nsum_check runs PROGRAM on the walker and native: native answers the
// walker's text, something ran native, and a sum folded its comprehension
// exactly when FOLDS
fn nsum_check(dir string, program string, folds bool, may_bail bool) {
	walker := nsum_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	native := nsum_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == walker.exit_code, 'native rc ${native.exit_code} vs walker ${walker.exit_code}: ${native.output}'
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
	if !may_bail {
		assert !native.output.contains('cx-native: bail'), 'a native run bailed: ${native.output}'
	}
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	got := lines.filter(it == 'cx-native: sum folds its comprehension').len > 0
	assert got == folds, 'sum folds ${got}, expected ${folds}: ${native.output}'
}

fn test_a_native_sum_folds_its_comprehension_s_yields() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nsum_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nsum_check(dir, nsum_rows, true, false)
	nsum_check(dir, nsum_int, true, false)
	nsum_check(dir, nsum_over, true, true)
}
