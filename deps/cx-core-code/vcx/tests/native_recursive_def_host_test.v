module main

import os
import testenv

// native_recursive_def_host_test.v — a native function that calls a recursive pure def
// (directly, or mutually through another) inlines the first call and hands the
// call of it again to the evaluator, never inlining to the depth limit
// (cx-private#1995, DIVERGE-1: fannkuch-redux's tally from main's [par] lambda
// was refused at call_d array:join).
// walker == compiled == native.

const native_recursive_program = '[?lib \x27cx-stdlib/array\x27 as=array]
[?def rot (\$p \$d) [\$array:join ([\$array:subarray \$p [+ \$d 1] [\$count \$p]], [\$array:subarray \$p 1 \$d])]]
[?def t (\$p \$k) [?if [<= \$k 1] [then [\$array:get \$p 1]] [else [\$sum [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$t [\$rot \$p \$d] [- \$k 1]]]]]]]]
[?def ev (\$n) [?if [= \$n 0] [then 1] [else [\$od [- \$n 1]]]]]
[?def od (\$n) [?if [= \$n 0] [then 0] [else [\$ev [- \$n 1]]]]]
[?def main (\$n) [?let [= \$s [?for-array [in \$i [\$range 1 \$n]] [yield \$i]]] [?map [\$range 0 [- \$n 1]] [using [?fn (\$b) [+ [\$t [\$rot \$s \$b] [- \$n 1]] [\$ev [+ \$b \$n]]]]] [par]]]]
[?for [in \$n [\$range 2 6]] [yield [\$main \$n]]]'

fn nrec_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_recursive_program)}')
}

fn test_the_native_backend_calls_a_recursive_pure_def_through_the_evaluator() {
	walker := nrec_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := nrec_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nrec_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nrec_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('refused') && it.contains(' at call_d'))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
