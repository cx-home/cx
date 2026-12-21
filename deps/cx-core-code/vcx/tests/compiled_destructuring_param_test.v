module main

import os
import testenv

// compiled_destructuring_param_test.v — the compiled tree runs a def with a
// destructuring parameter (cx-private#1980, DIVERGE-1): compile_def refused
// it (`at a destructuring parameter`). The pattern's names take slots after
// the parameters', each read back from the walker's own binding
// (build_param_call_env destructures; run_compiled_bound). Edge cases: a
// wildcard, a rest binder, a map pattern, and an argument the pattern does not
// match (the walker's refusal, the same answer). walker == compiled == native.

const destr_program = '[?def f ((\$a, \$b) \$n) [+ \$a \$b \$n [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def g ({x: \$x} \$n) [+ \$x \$n [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def w ((\$a, _) \$n) [+ \$a \$n]]
[?def r ([\$h, *\$t] \$n) [+ \$h [\$count \$t] \$n]]
[?for [in \$i [\$range 1 6]] [yield ([\$f (1, 2) \$i], [\$g {x: 5} \$i], [\$w (7, 8) \$i], [\$r [1, 2, 3] \$i], [?else [\$f (1, 2, 3) \$i] \x27refused\x27])]]'

fn destr_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(destr_program)}')
}

fn test_the_compiled_tree_runs_destructuring_parameters() {
	walker := destr_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := destr_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('destructuring'))
	assert refused.len == 0, 'the compiled tree refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_destr_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		native := destr_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
