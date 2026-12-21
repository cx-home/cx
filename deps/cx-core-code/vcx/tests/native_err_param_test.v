module main

import os
import testenv

// native_err_param_test.v — an err that a `::err` parameter receives is a
// native argument (cx-private#1963, DIVERGE-1: "every shape the walker takes
// as an argument the native backend takes"): it travels as its own opaque
// shape (errv), native code returns it, binds it and reads its steps
// (apply_value_path through ctx->hcall), and passes it to no call, operator,
// builtin or literal — there the def stays compiled, whose rule answers the
// err. walker == compiled == native; no "outside the native shapes" line.

const err_param_program = '[?def code (\$e::err \$n) [?let [= \$c \$e@code] (\$c, \$n)]]
[?def keep (\$e::err \$n) [?if [> \$n 2] [then \$e] [else \$e]]]
[?def f (\$x \$n) [+ 1 \$n]]
[?def pass (\$e::err \$n) [\$f \$e \$n]]
[?let [= \$e [err code=\x27x\x27]] [?for [in \$i [\$range 1 6]] [yield ([\$code \$e \$i], [?match [\$keep \$e \$i] [case _::err \x27kept\x27] [else \x27lost\x27]], [?match [\$pass \$e \$i] [case _::err \x27err\x27] [else \x27ran\x27]])]]]'

fn err_param_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(err_param_program)}')
}

fn test_an_err_parameter_is_a_native_argument() {
	walker := err_param_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('(x, 1)') && walker.output.contains("kept") && walker.output.contains("err"), walker.output
	compiled := err_param_run('CX_NATIVE=0')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_errparam_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := err_param_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert !lines.any(it.contains('outside the native shapes') || it.contains('declined: an err argument')), native.output
	loaded := lines.filter(it.starts_with('cx-native: ') && it.contains('/cx-native/'))
	assert loaded.len >= 1, 'native functions loaded: ${loaded.len}\n${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
