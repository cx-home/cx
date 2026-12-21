module main

import os
import testenv

// native_reduce_opaque_source_test.v — a [?reduce] over a source of no native
// shape (an empty array, a mixed-kind array) inside a native function runs
// through the compiled tree's evaluation of the fold where it sits
// (cx-private#2001, DIVERGE-1: the function was refused at reduce).
// walker == compiled == native.

const native_reduce_opaque_program = '[?def f (\$xs \$k) [?reduce \$xs [using [?fn (\$s \$b) [+ \$s [* \$b \$k]]]] [init 0]]]
[?for [in \$n [\$range 0 5]] [yield ([\$f [] \$n], [\$f [?for-array [in \$i [\$range 1 \$n]] [yield \$i]] 2], [\$f [] \$n], [\$f [1, 2.5e0] \$n])]]'

fn nropq_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_reduce_opaque_program)}')
}

fn test_the_native_backend_folds_a_source_of_no_native_shape() {
	walker := nropq_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := nropq_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nropq_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nropq_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('cx-native: refused') && it.contains(' at reduce'))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
