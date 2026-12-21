module main

import os
import testenv

// compiled_param_shapes_test.v — the compiled tree runs a def with a typed, a
// named, a rest or a defaulted parameter (cx-private#1979, DIVERGE-1):
// compile_def left every such def to the walker, silently. Typed parameters
// bind positionally (their `::T` is erased off --strict; under --strict the
// walker checks it, CXER0206, and the compiled run stands aside); named, rest
// and defaulted ones take the walker's own binding (build_param_call_env),
// each value read into its slot (run_compiled_bound). Edge cases: a type
// mismatch under --strict (the same refusal), an err a `::err` parameter
// receives, a named argument given and left to its default, an empty and a
// full rest, a defaulted positional given and left out, a labelled call
// inside a compiled body (exec_call_d_labelled).
// walker == compiled == native.

const param_shapes_program = '[?def t (\$x::int \$n) [+ \$x \$n [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def gr (\$n \$g="hi") [\$concat \$g \x27 \x27 [\$string [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]]
[?def rs (\$n *\$xs) [+ \$n [\$count \$xs] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def dp (\$n \$k::int 7) [+ \$n \$k [\$count [?for [in \$j [\$range 1 \$n]] [yield \$j]]]]]
[?def ep (\$e::err \$n) [?let [= \$c \$e@code] [\$concat \$c [\$string [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]]]
[?let [= \$e [err code=\x27x\x27]] [?for [in \$i [\$range 1 6]] [yield ([\$t 1 \$i], [\$gr \$i], [\$gr \$i g="yo"], [\$rs \$i], [\$rs \$i 1 2 3], [\$dp \$i], [\$dp \$i 1], [\$ep \$e \$i])]]]'

const strict_mismatch_program = '[?def t (\$x::int \$n) [+ \$x \$n]]
[?for [in \$i [\$range 1 6]] [yield [?else [\$t \x27s\x27 \$i] \x27refused\x27]]]'

fn param_shapes_run(env string, flags string, prog string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} ${flags} -e ${os.quoted_path(prog)}')
}

fn test_the_compiled_tree_runs_defs_with_parameter_forms() {
	walker := param_shapes_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', '', param_shapes_program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains("'yo 1'") && walker.output.contains("'hi 1'"), walker.output
	compiled := param_shapes_run('CX_NATIVE=0 CX_NATIVE_TRACE=1', '', param_shapes_program)
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused'))
	assert refused.len == 0, 'the compiled tree refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	sw := param_shapes_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', '--strict', strict_mismatch_program)
	sc := param_shapes_run('CX_NATIVE=0', '--strict', strict_mismatch_program)
	assert sc.output == sw.output && sc.exit_code == sw.exit_code, 'strict compiled ${sc.output} vs walker ${sw.output}'
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_pshapes_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		native := param_shapes_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync', '', param_shapes_program)
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
