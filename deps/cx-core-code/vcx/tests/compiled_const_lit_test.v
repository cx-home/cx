module main

import os
import testenv

// compiled_const_lit_test.v — the compiled tree takes a def holding a bare
// `null`, an element literal with attributes or children, or an empty map
// literal (cx-private#1974, DIVERGE-1): each was refused (`at cx.ProgramCall
// null`, `at cx.ProgramLiteral cx_element x`, `at cx.ProgramLiteral map_lit`).
// A literal that reads nothing but literals is eval_literal's per evaluation
// (the walker's own reading); bare `null` is the null scalar. Edge cases: null
// compared and passed on, an element's attribute and child read back, an empty
// map a later step extends. walker == compiled == native, no such refusal.

const const_lit_program = '[?lib \x27cx-stdlib/map\x27 as=map]
[?def nul (\$n) [?let [= \$v null] (\$v, [= \$v null], [= \$n null], \$n)]]
[?def el (\$n) [?let [= \$e [x a=1 [y 2]]] (\$e, \$e@a, \$n)]]
[?def el2 (\$n) ([x], [x b=\x27s\x27], [p [q [r 1]]], \$n)]
[?def em (\$n) [?let [= \$m {}] (\$m, [\$map:size \$m], [\$map:put \$m \x27k\x27 \$n], [\$map:size [\$map:put \$m \x27k\x27 \$n]])]]
[?for [in \$i [\$range 1 6]] [yield ([\$nul \$i], [\$el \$i], [\$el2 \$i], [\$em \$i])]]'

fn const_lit_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(const_lit_program)}')
}

fn test_the_compiled_tree_takes_constant_literals() {
	walker := const_lit_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := const_lit_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && (it.contains('ProgramCall null')
		|| it.contains('cx_element') || it.contains('map_lit')))
	assert refused.len == 0, 'the compiled tree refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_constlit_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		native := const_lit_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
