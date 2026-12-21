module main

import os
import testenv

// compiled_err_arg_test.v — a call with an err-value argument answers the err
// unless the parameter it binds is typed `::err` (the error-as-value rule,
// eval_call / err_param_receives), in the compiled backend as in the walker
// (cx-private#1971, DIVERGE-1): the compiled call node evaluated the arguments
// and ran the body over the err, `2 3 4` where the walker answers the err.
// The err reaches the compiled body through a `::err` parameter (run's $v).
// Edge cases: the err first and in a later position, a `::err` parameter that
// receives it, a tail self call over an err. walker == compiled == native.

const err_arg_program = '[?def f (\$x \$n) [+ 1 \$n]]
[?def g (\$n \$x) [* 2 \$n]]
[?def h (\$e::err \$n) [?str "{\$e@code} {\$n}"]]
[?def walk (\$x \$n \$acc) [?if [= \$n 0] [then \$acc] [else [\$walk \$x [- \$n 1] [+ \$acc 1]]]]]
[?def run (\$v::err \$k) [?for [in \$i [\$range 1 \$k]] [yield ([\$f \$v \$i], [\$g \$i \$v], [\$h \$v \$i], [\$walk \$v 3 0], [\$walk 0 3 \$i], [\$f 0 \$i])]]]
[?let [= \$e [err code=\x27x\x27]] [?for [in \$r [\$range 1 6]] [yield [\$run \$e 3]]]]'

fn err_arg_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(err_arg_program)}')
}

fn test_a_compiled_call_over_an_err_argument_answers_the_err() {
	walker := err_arg_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains("([err code=x], [err code=x], \'x 3\', [err code=x], 6, 4)"), walker.output
	compiled := err_arg_run('CX_NATIVE=0')
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_errarg_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		native := err_arg_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync')
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
