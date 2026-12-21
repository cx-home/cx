module main

import os
import testenv

// compiled_else_test.v — the compiled tree runs [?else E D] (cx-private#1981,
// DIVERGE-1): it was refused `at cx.ProgramDirective else`. E's value unless
// it is absent (then D's); an err or a throw in E bails, so the walker applies
// eval_else's whole rule. Edge cases: E answers a value, absence, an err, a
// throw, a name with no callable (passes through, as the walker passes it),
// and a nested [?else]. walker == compiled == native, no such refusal.

const else_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def v (\$n) [+ [?else [+ \$n 1] 0] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def a (\$n) [+ [?else [\$first ()] \$n] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def e (\$n) [+ [?else [\$str:to-int \x27x\x27 10] \$n] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def t (\$n) [+ [?else [/ \$n 0] 7] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def nest (\$n) [?else [?else [\$first ()] [\$first ()]] [* \$n 2]]]
[?def nc (\$n) [?else [\$no-such-verb \$n] 0]]
[?for [in \$i [\$range 1 6]] [yield ([\$v \$i], [\$a \$i], [\$e \$i], [\$t \$i], [\$nest \$i], [?match [\$nc \$i] [case _::err \x27passed\x27] [else \x27coalesced\x27]])]]'

fn else_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(else_program)}')
}

fn test_the_compiled_tree_runs_else() {
	walker := else_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := else_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('ProgramDirective else'))
	assert refused.len == 0, 'the compiled tree refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_else_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		native := else_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
