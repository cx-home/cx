module main

import os
import testenv

// native_inlined_callee_host_test.v — a def the native backend would inline but whose body leaves
// the native subset ([?to-array [?map … [par]]]) is called through the evaluator
// from the native caller (cx-private#1996, DIVERGE-1: spectral-norm's ata
// inlining times was refused at to_seq array).
// walker == compiled == native.

const native_inlined_callee_program = '[?def tw (\$u) [?to-array [?map [\$range 1 [\$count \$u]] [using [?fn (\$i) [\$sum [?for [in \$x \$u] [yield [* \$x \$i]]]]]] [par]]]]
[?def tw2 (\$u) [\$tw [\$tw \$u]]]
[?for [in \$k [\$range 0 5]] [yield [\$tw2 [?for-array [in \$_ [\$range 1 \$k]] [yield 1.5e0]]]]]'

fn ninl_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_inlined_callee_program)}')
}

fn test_the_native_backend_calls_a_callee_outside_the_subset_through_the_evaluator() {
	walker := ninl_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := ninl_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_ninl_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := ninl_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('refused') && it.contains(' at to_seq'))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
