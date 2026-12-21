module main

import os
import testenv

// native_opaque_ops_test.v — the native backend runs a def that calls a module
// verb on an opaque value or reads a step of one (cx-private#1976, DIVERGE-1):
// `[$map:put $m 'k' $n]` over an empty map was refused `at call_d map:put`,
// `$e@a` over an element `at path e`. The verb is the evaluator's builtin, the
// step apply_value_path, through ctx->hcall; the answers travel opaque. Edge
// cases: a missing attribute, a child step, a record's opaque member, a verb
// that answers a map and one that answers an int. walker == compiled == native.

const opaque_ops_program = '[?lib \x27cx-stdlib/map\x27 as=map]
[?def em (\$n) [?let [= \$m {}] (\$m, [\$map:size \$m], [\$map:put \$m \x27k\x27 \$n])]]
[?def el (\$n) [?let [= \$e [x a=1 [y 2]]] (\$e@a, \$e@b, \$e/y, \$n)]]
[?def rm (\$n) [?let [= \$r {a: {}, b: \$n}] (\$r.a, \$r.b)]]
[?for [in \$i [\$range 1 6]] [yield ([\$em \$i], [\$el \$i], [\$rm \$i])]]'

fn opaque_ops_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(opaque_ops_program)}')
}

fn test_the_native_backend_reads_and_calls_over_opaque_values() {
	walker := opaque_ops_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := opaque_ops_run('CX_NATIVE=0')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_opqops_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := opaque_ops_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused'))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	loaded := lines.filter(it.starts_with('cx-native: ') && it.contains('/cx-native/'))
	assert loaded.len >= 3, 'native functions loaded: ${loaded.len}\n${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
