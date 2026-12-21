module code

import os

// compiled_plain_shadow_test.v — cx-private#1923, sql-roundtrips at k = 1.
// The program's worker is `[?def work impure ($dir $w $first $last) …]`, and
// its SELECT step `[?fn ($acc $i) [+ $acc [cast [$first [$sql-query …]/row/score] :int]]]`
// calls the builtin first while `$first`, the def's parameter, holds an int. A
// binding that holds a plain value does not capture a call: the walker calls
// past it, to the def or builtin of the name (eval_call_dispatch; code.md
// §6.1, program-shadow-007). The compiled run bailed on any binding of the
// name, so the step's compiled body bailed on its first call, three times, and
// then every step of the million walked: 1.53 s for 1,000,000 SELECTs in the
// def against 1.12 s for the same loop at the top level (box-2, cx interpreted).
// The run now bails only on a binding a call would apply (a closure, a partial,
// a def's value, an err), as the walker would have.

fn cps_bails_and_runs() (u64, u64) {
	mut bails := u64(0)
	mut runs := u64(0)
	compiled_lambda_mu.@lock()
	for _, e in g_compiled_lambdas {
		if !isnil(e.cd) {
			bails += e.cd.bails
			runs += e.cd.runs
		}
	}
	compiled_lambda_mu.unlock()
	return bails, runs
}

fn test_a_plain_value_bound_over_a_builtin_keeps_an_effectful_lambda_compiled() {
	if compiled_off_skip(@FN) {
		return
	}
	caps_set_all()
	effects_trace_disable()
	p := os.join_path(os.temp_dir(), 'cps-${os.getpid()}.txt')
	os.write_file(p, 'abc\n') or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?def sel impure (\$path \$first \$last)\n  [?let [= \$h [\$io:open \$path \"r\"]]\n    [?reduce [\$range 1 \$last] [using [?fn (\$acc \$i) [+ \$acc [\$first (\$i, [\$io-tell \$h])]]]] [init 0]]]]\n[\$sel '${p}' 7 1000]"
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '500500', got
	bails, runs := cps_bails_and_runs()
	assert bails == 0, 'the step bailed ${bails} times (runs ${runs}): `\$first` bound to an int sent the builtin call to the walker'
	assert runs >= 1000, 'only ${runs} of 1,000 steps ran compiled'
}

fn test_a_callable_binding_still_takes_the_call() {
	caps_set_all()
	effects_trace_disable()
	prog := '[?def sel (\$first \$last)\n  [?reduce [\$range 1 \$last] [using [?fn (\$acc \$i) [+ \$acc [\$first \$i]]]] [init 0]]]\n[\$sel [?fn \$x [* \$x 2]] 100]'
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	assert got.trim_space() == '10100', got
}

fn test_a_plain_value_over_a_builtin_answers_as_the_walker() {
	caps_set_all()
	effects_trace_disable()
	for prog, want in {
		'[?def sel (\$count \$last) [?reduce [\$range 1 \$last] [using [?fn (\$acc \$i) [+ \$acc [\$count (\$i, \$i)]]]] [init 0]]]\n[\$sel 9 10]':   '20'
		"[?def sel (\$first \$last) [\$sum [?for [in \$i [\$range 1 \$last]] [yield [\$first (\$i, \$first)]]]]]\n[\$sel 'x' 3]":                     '6'
		'[?def sel (\$first \$last) [?reduce [\$range 1 \$last] [using [?fn (\$acc \$i) [+ \$acc [\$first \$last (\$i,)]]]] [init 0]]]\n[\$sel 1 2]': 'E_'
	} {
		got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
		if want == 'E_' {
			assert got.contains('err') || got.starts_with('ERR'), '${prog}: ${got}'
		} else {
			assert got.trim_space() == want, '${prog}: ${got}'
		}
	}
}
