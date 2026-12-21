module main

import os
import testenv

// native_loop_empty_init_test.v — a native [?loop] whose loop name starts as
// the empty array `[]` and is continued with an array of scalars takes that
// array's shape (cx-private#1934, spectral-norm's main: [= $v []] continued
// with [$ata $u], A[f]). The empty literal is the empty tree (R) everywhere
// else, so the continue refused ("value 3 A[f] is not the loop name's R"),
// the whole def stayed on the compiled tree, and every round's vectors
// crossed into and out of the native ata as nodes — spectral-norm OUT's run
// bytes, +1.14 MB at N=1000 against Go's +0.18. walker == native.

// a ten-round loop of the spectral-norm shape: v starts [] and is carried
// as the previous u (each def is called past the sync mode's hot count)
const nloop_empty = '[?def step (\$u) [?for-array [in \$x \$u] [yield [* \$x 0.5e0]]]]
[?def go (\$n) [?let [= \$f [?loop [= \$r 0] [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [= \$v []]
  [?if [= \$r 10] [then [break {u: \$u, v: \$v}]] [else [?let [= \$v [\$step \$u]] [continue [+ \$r 1] [\$step \$v] \$v]]]]]]
  [+ [\$sum \$f.u] [\$sum \$f.v]]]]
[?for [in \$k (3, 4, 5, 6, 7)] [yield [\$go \$k]]]'

// the same loop with its round count a parameter: at 0 it breaks before
// any continue and v is still the empty array (its sum 0)
const nloop_empty0 = '[?def step (\$u) [?for-array [in \$x \$u] [yield [* \$x 0.5e0]]]]
[?def go (\$n \$m) [?let [= \$f [?loop [= \$r 0] [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [= \$v []]
  [?if [= \$r \$m] [then [break {u: \$u, v: \$v}]] [else [?let [= \$v [\$step \$u]] [continue [+ \$r 1] [\$step \$v] \$v]]]]]]
  [+ [\$sum \$f.u] [\$count \$f.v]]]]
[?for [in \$k (2, 0, 1, 0, 3, 0)] [yield [\$go 4 \$k]]]'

fn nloop_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn nloop_check(dir string, program string) {
	walker := nloop_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	assert walker.exit_code == 0, walker.output
	native := nloop_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert !native.output.contains("is not the loop name's"), 'the loop refused: ${native.output}'
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
}

fn test_a_loop_name_that_starts_empty_takes_the_continued_array_shape() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nloope_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nloop_check(dir, nloop_empty)
	nloop_check(dir, nloop_empty0)
}
