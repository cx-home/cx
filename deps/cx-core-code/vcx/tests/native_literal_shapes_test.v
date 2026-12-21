module main

import os
import testenv

// native_literal_shapes_test.v — the native backend takes a sequence literal
// of mixed item shapes and a literal outside its kinds (cx-private#1975,
// DIVERGE-1): `({a: 1}, $n)`, `((), $n)`, `((true, false, 1), $n)`,
// `([= $n 1], [!= $n 1], $n)` were refused `at seq`, `:kw` `at lit`, and the
// compiled tree's constant literals (cx-private#1974) `at wlit`. Such a literal
// is built by the evaluator through ctx->hcall and travels opaque. Edge cases:
// an empty sequence, a nested mixed sequence, a keyword compared and passed
// on. walker == compiled == native, no such refusal.

const literal_shapes_program = '[?def f1 (\$n) [?let [= \$v {a: 1}] (\$v, \$n)]]
[?def f2 (\$n) [?let [= \$v ()] (\$v, \$n)]]
[?def f3 (\$n) [?let [= \$v (true, false, 1)] (\$v, \$n)]]
[?def f4 (\$n) [?let [= \$v :kw] (\$v, [= \$v :kw], [= \$v :other], \$n)]]
[?def f5 (\$n) ([= \$n 1], [!= \$n 1], \$n)]
[?def f6 (\$n) ((1, \x27s\x27), (\$n, (true,)), ())]
[?def f7 (\$n) [?let [= \$v null] [= \$e [x a=1]] (\$v, \$e, \$n)]]
[?for [in \$i [\$range 1 6]] [yield ([\$f1 \$i], [\$f2 \$i], [\$f3 \$i], [\$f4 \$i], [\$f5 \$i], [\$f6 \$i], [\$f7 \$i])]]'

fn literal_shapes_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(literal_shapes_program)}')
}

fn test_the_native_backend_takes_mixed_literals() {
	walker := literal_shapes_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := literal_shapes_run('CX_NATIVE=0')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_litshapes_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := literal_shapes_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused') && (it.ends_with(' at seq ')
		|| it.ends_with(' at lit ') || it.ends_with(' at wlit ') || it.ends_with(' at arr ')))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	loaded := lines.filter(it.starts_with('cx-native: ') && it.contains('/cx-native/'))
	assert loaded.len >= 7, 'native functions loaded: ${loaded.len}\n${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
