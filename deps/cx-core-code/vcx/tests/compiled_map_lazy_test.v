module main

import os
import testenv

// compiled_map_lazy_test.v — the compiled backend runs [?map S [using FN]] without
// [par] as the walker's lazy iterator over the parked transform
// (cx-private#1999, DIVERGE-1: refused at cx.ProgramDirective map): a lambda
// capturing a let-bound name, a parameter, nothing; an empty source; a step
// answering an err.
// walker == compiled == native.

const compiled_map_lazy_program = '[?def m (\$n) [?let [= \$s [* \$n 10]] [?map [\$range 1 \$n] [using [?fn (\$b) [+ \$s \$b]]]]]]
[?def m2 (\$n) [?map [\$range 1 \$n] [using [?fn (\$b) [+ \$n \$b]]]]]
[?def m3 (\$n) [?map [?for-array [in \$i [\$range 1 \$n]] [yield \$i]] [using [?fn (\$b) [* 2 \$b]]]]]
[?def m4 (\$n) [?else [\$first [?map [\$range 1 \$n] [using [?fn (\$b) [\$idiv \$n [- \$b 1]]]]]] \x27err\x27]]
[?for [in \$n [\$range 0 3]] [yield ([\$m \$n], [\$m2 \$n], [\$m3 \$n], [\$m4 \$n])]]'

fn cmapl_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(compiled_map_lazy_program)}')
}

fn test_the_compiled_backend_runs_a_serial_map() {
	walker := cmapl_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := cmapl_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective map'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_cmapl_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := cmapl_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('refused') && it.contains('at cx.ProgramDirective map'))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
