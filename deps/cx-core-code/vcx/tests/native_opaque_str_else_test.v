module main

import os
import testenv

// native_opaque_str_else_test.v — the native backend renders a [?str] hole over
// an opaque value (cx-private#1991: `at str_ hole o`) through the walker's
// rendering, and runs [?else E D] over a value that may be absent, an opaque
// value or a sequence (cx-private#1992: `at else_ over a value that may be
// absent`) with eval_else's test, D only when E is absent. A non-scalar hole is
// the walker's CXER0100 on every backend. walker == compiled == native.

const str_hole_program = '[?lib \x27cx-stdlib/set\x27 as=set]
[?def h (\$x \$n) [?str "{\$x}/{\$n}/{[\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]}"]]
[?for [in \$i [\$range 1 4]] [yield ([\$h null \$i], [\$h :k \$i], [?else [\$h [\$set:of (1, 2)] \$i] \x27non-scalar\x27], [?else [\$h () \$i] \x27empty\x27])]]'

const else_absent_program = '[?lib \x27cx-stdlib/set\x27 as=set]
[?def a (\$n) [+ [?else [\$first ()] \$n] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def o (\$x \$n) [+ [\$count [?else \$x [\$set:of (9)]]] \$n]]
[?def s (\$n) [\$count [?else [?for [in \$k [\$range 1 \$n]] [where [> \$k 3]] [yield \$k]] (0, 0)]]]
[?for [in \$i [\$range 1 6]] [yield ([\$a \$i], [\$o null \$i], [\$o [\$set:of (1, 2)] \$i], [\$o () \$i], [\$s \$i])]]'

fn str_else_run(env string, prog string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn check_three_ways(prog string, tag string, form string) {
	walker := str_else_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', prog)
	assert walker.exit_code == 0, walker.output
	compiled := str_else_run('CX_NATIVE=0', prog)
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := str_else_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', prog)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('cx-native: refused') && it.contains(form))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

fn test_the_native_backend_renders_an_opaque_str_hole() {
	check_three_ways(str_hole_program, 'strhole', 'at str_ hole')
}

fn test_the_native_backend_runs_else_over_a_value_that_may_be_absent() {
	check_three_ways(else_absent_program, 'elseabs', 'at else_')
}
