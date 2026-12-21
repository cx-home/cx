module main

import os
import testenv

// compiled_fn_value_call_test.v — the compiled backend runs a def that binds a [?fn] value
// and calls it through its local name (cx-private#1998, DIVERGE-1: n-body's
// offset was refused at cx.ProgramDirective fn): a lambda capturing a
// parameter, a let-bound name, and one passed on as an argument; a lambda
// written inside a lambda reads a name of the outer let (its capture is the
// outer lambda's: flow_vocabulary_gate's nested [$flat … [?fn …]]).
// walker == compiled == native.

const compiled_fn_value_program = '[?def ap (\$f \$x) [\$f \$x]]
[?def g (\$xs) [?let [= \$p [?fn (\$k) [?reduce \$xs [using [?fn (\$s \$b) [+ \$s [* \$b \$k]]]] [init 0]]]] ([\$p 2], [\$p 3])]]
[?def h (\$n) [?let [= \$m [* \$n 10]] [= \$q [?fn (\$k) [+ \$m \$k \$n]]] ([\$q 1], [\$ap \$q 5], [\$ap [?fn (\$z) [* \$z \$n]] 4])]]
[?def ap2 (\$xs \$f) [?to-sequence [?for [in \$x \$xs] [yield [\$f \$x]]]]]
[?let [= \$gg 100] [= \$words (\x27a\x27, \x27b\x27)]
  ([?for [in \$n [\$range 0 3]] [yield ([\$g [?for-array [in \$i [\$range 1 \$n]] [yield \$i]]], [\$h \$n])]], [\$ap2 (1, 2, 3) [?fn (\$x) [\$ap2 \$words [?fn (\$w) [\$concat \$w [\$string [+ \$x \$gg]]]]]]])]'

fn cfnv_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(compiled_fn_value_program)}')
}

fn test_the_compiled_backend_runs_a_bound_lambda_and_its_call() {
	walker := cfnv_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := cfnv_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective fn'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_cfnv_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := cfnv_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('refused') && it.contains('at cx.ProgramDirective fn'))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

// cx-core-code#171: a [?match] whose scrutinee calls an impure closure, with an
// [err …] arm, runs the call once — the compiled tree ran it, bailed at the arm
// and the walker ran it again. walker == compiled == native, one byte each.
fn test_a_closure_scrutinee_under_an_err_arm_runs_once() {
	dir := os.join_path(os.temp_dir(), 'cx_cfnv171_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	log := os.join_path(dir, 'm8.log')
	prog := os.join_path(dir, 'm8.cx')
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io]\n[?def eff impure () [?let [= \$w [\$io:append-file \"${log}\" \"q\"]] null]]\n[?def run1 (\$g) [?match [\$g] [case [err code=\$c message=\$m] 1] [else 0]]]\n[\$run1 [?fn () [\$eff]]]\n") or {
		panic(err)
	}
	cx := testenv.cx_bin()
	for env in ['CX_COMPILED_DEFS=0 CX_NATIVE=0', 'CX_NATIVE=0', 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync'] {
		os.rm(log) or {}
		r := os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert r.exit_code == 0, r.output
		assert r.output.trim_space() == '0', '${env}: ${r.output}'
		assert os.read_file(log) or { '' } == 'q', '${env}: the closure ran ${(os.read_file(log) or { '' }).len} times'
	}
}

// cx-private#2007: a compiled [?to-array [?map … [par]]] reads the [par] map's
// eager iterator — it bailed there after the map ran, and the walker ran the
// map (and an impure closure the lambda calls) again. walker == compiled ==
// native, three bytes each.
fn test_a_par_map_under_to_array_runs_its_closure_once_per_item() {
	dir := os.join_path(os.temp_dir(), 'cx_cfnvpar_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	log := os.join_path(dir, 'p3.log')
	prog := os.join_path(dir, 'p3.cx')
	os.write_file(prog, "[?lib 'cx-stdlib/io' as=io]\n[?def eff impure (\$x) [?let [= \$w [\$io:append-file \"${log}\" \"q\"]] \$x]]\n[?def f (\$g) [?to-array [?map (1, 2, 3) [using [?fn (\$x) [\$g \$x]]] [par]]]]\n[\$f [?fn (\$x) [\$eff \$x]]]\n") or {
		panic(err)
	}
	cx := testenv.cx_bin()
	for env in ['CX_COMPILED_DEFS=0 CX_NATIVE=0', 'CX_NATIVE=0', 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync'] {
		os.rm(log) or {}
		r := os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert r.exit_code == 0, r.output
		assert r.output.trim_space() == '[1, 2, 3]', '${env}: ${r.output}'
		assert os.read_file(log) or { '' } == 'qqq', '${env}: the closure ran ${(os.read_file(log) or { '' }).len} times'
	}
}
