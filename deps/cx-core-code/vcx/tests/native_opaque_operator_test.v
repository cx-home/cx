module main

import os
import testenv

// native_opaque_operator_test.v — the native backend runs an arithmetic or a
// comparison operator with an opaque operand beside an int or a float
// (cx-private#1993, DIVERGE-1: `at op *`, n-body's offset): the evaluator's own
// operator, its answer read in the native operand's kind (a comparison's a
// bool). walker == compiled == native.

const opaque_operator_program = '[?lib \x27cx-stdlib/map\x27 as=map]
[?def p (\$b \$k \$n) [+ [* [\$map:get \$b \$k] 2.0e0] [\$count [?for [in \$j [\$range 1 \$n]] [yield \$j]]]]]
[?def q (\$b \$k \$n) [- [\$map:get \$b \$k] \$n]]
[?def c (\$b \$k \$n) [?if [< [\$map:get \$b \$k] \$n] [then 1] [else 0]]]
[?for [in \$i [\$range 1 6]] [yield ([\$p {vx: 1.5e0, vy: 2} \x27vx\x27 \$i], [\$p {vx: 1.5e0, vy: 2} \x27vy\x27 \$i], [\$q {a: 7} \x27a\x27 \$i], [\$q {a: 7.5e0} \x27a\x27 \$i], [\$c {a: 3} \x27a\x27 \$i])]]'

fn opaque_operator_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(opaque_operator_program)}')
}

fn test_the_native_backend_runs_an_operator_over_an_opaque_operand() {
	walker := opaque_operator_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := opaque_operator_run('CX_NATIVE=0')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_opqop_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := opaque_operator_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('cx-native: refused') && it.contains(' at op '))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
