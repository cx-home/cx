module main

import os
import testenv

// compiled_reduce_partial_step_test.v — the compiled backend runs a [?reduce]
// whose step is an operator's partial application, `[using [- _ _]]`
// (cx-private#1994, DIVERGE-1: `at cx.ProgramDirective reduce`, n-body's
// energy): the holes are the accumulator and the item, in order. walker ==
// compiled == native.

const reduce_partial_program = '[?def en (\$xs) [?reduce [?for [in \$x \$xs] [yield [* \$x 2]]] [using [- _ _]] [init 0]]]
[?def fl (\$xs \$n) [?reduce \$xs [using [* _ _]] [init [+ \$n 0.5e0]]]]
[?def lt (\$xs) [?reduce \$xs [using [< _ _]] [init 0]]]
[?def em (\$n) [?reduce [?for [in \$k [\$range 1 \$n]] [where [> \$k 3]] [yield \$k]] [using [+ _ _]] [init 100]]]
[?for [in \$i [\$range 1 6]] [yield ([\$en [1, 2, \$i]], [\$fl [2, 3.0e0] \$i], [?else [\$lt [5]] \x27refused\x27], [\$em \$i])]]'

fn reduce_partial_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(reduce_partial_program)}')
}

fn test_the_compiled_backend_runs_a_reduce_with_an_operator_partial_step() {
	walker := reduce_partial_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := reduce_partial_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('reduce'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_redpart_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := reduce_partial_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
	assert native.exit_code == 0, native.output
	assert native.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
