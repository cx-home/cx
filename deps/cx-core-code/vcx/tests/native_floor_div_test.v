module main

import os
import testenv

// native_floor_div_test.v — cx-private#2047 (the cx pivots queries' date
// helper cb-days): `[$math:floor-div A B]` and `[$math:floor-mod A B]` of two
// ints run in native code — the truncated quotient moved one step down when the
// remainder's sign disagrees with the divisor's, as math_floor_divmod's int
// lane. Before, the builtin's call was a 'bfn' host site with an opaque answer,
// so where no training run had noted the def's answer (a branch the training
// run never took: cb-cell's date branch in the queries whose answers hold no
// date, q01 q05 q07 q10 q21) cb-days' [+ … [$cbmath:floor-div $yoe 4] …] was
// refused at op +, its call went through the evaluator, and cb-cell was
// refused at cast — 'fell back at cb-cell: ran on the compiled tree: refused
// at cast' with CB_CK=1. A zero divisor (an err) and MIN / -1 (a bigint
// floor-div answers) leave the native run, and the walker answers them.

fn nfd_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// nfd_check: SRC's walker answer under each of ENVS is WANTS' (CX_NATIVE=0's
// too). Built (--native-only when STRICT; the training run with no variable
// set, so the branch ENVS turn on is never trained) its executable answers
// the same under CX_NATIVE_STRICT=list, with no fallback when STRICT
fn nfd_check(name string, src string, envs []string, wants []string, strict bool) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nfd-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	for i, e in envs {
		walker := os.execute('env ${e} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert walker.exit_code == 0, '${name} walker [${e}]: ${walker.output}'
		assert walker.output.trim_space() == wants[i], '${name} walker [${e}] ${walker.output}'
		interp := os.execute('env ${e} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert interp.exit_code == 0, '${name} CX_NATIVE=0 [${e}]: ${interp.output}'
		assert interp.output.trim_space() == wants[i], '${name} CX_NATIVE=0 [${e}] ${interp.output}'
	}
	if !nfd_kit() {
		return
	}
	flag := if strict { '--native --native-only' } else { '--native' }
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build ${flag} --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	if strict {
		assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	}
	assert b.exit_code == 0, '${name} build: ${b.output}'
	for i, e in envs {
		errf := os.join_path(dir, 'strict.err')
		run := os.execute("perl -e 'alarm 120; exec @ARGV' env ${e} HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
		list := os.read_file(errf) or { '' }
		if strict {
			assert !list.contains('fell back'), '${name} [${e}] strict run fell back: ${list}'
			assert run.exit_code == 0, '${name} [${e}] strict run: ${run.output} ${list}'
		}
		assert run.output.trim_space() == wants[i], '${name} [${e}] native ${run.output} vs walker ${wants[i]}'
	}
}

// cb-cell's date branch, never taken by the training run: cb-days inlined,
// its floor-divs native
fn test_cb_cell_date_branch_untrained_runs_native() {
	nfd_check('cell', "
[?lib 'cx-stdlib/strings' as=cbs]
[?lib 'cx-stdlib/math' as=cbmath]
[?def cb-days (\$s) [?let [= \$y0 [cast [\$cbs:slice \$s 1 4] :int]] [= \$m [cast [\$cbs:slice \$s 6 7] :int]] [= \$d [cast [\$cbs:slice \$s 9 10] :int]]
    [= \$y [?if [<= \$m 2] [then [- \$y0 1]] [else \$y0]]]
    [= \$era [\$cbmath:floor-div \$y 400]]
    [= \$yoe [- \$y [* \$era 400]]]
    [= \$doy [+ [\$cbmath:floor-div [+ [* 153 [?if [> \$m 2] [then [- \$m 3]] [else [+ \$m 9]]]] 2] 5] [- \$d 1]]]
    [= \$doe [- [+ [* \$yoe 365] [\$cbmath:floor-div \$yoe 4] \$doy] [\$cbmath:floor-div \$yoe 100]]]
  [- [+ [* \$era 146097] \$doe] 719468]]]
[?lib 'cx-stdlib/env' as=env]
[?def cell (\$v \$d) [?if \$d [then [cast [\$cb-days \$v] :float]] [else [cast [\$string-length \$v] :float]]]]
[?def main impure () [+ [\$cell '1996-03-13' [= [\$env:var-or-default 'NCO_D' '0'] '1']] 1.0e0]]
[\$main]
", ['', 'NCO_D=1'], ['1.1e1', '9.569e3'], true)
}

// floor-div and floor-mod over every pair of signs, exact quotients, an
// n-ary sum of floor-divs, and the builtin math-floor-div by its own name —
// in a branch the training run never took
fn test_floor_div_and_mod_of_ints_run_native() {
	nfd_check('signs', "
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/math' as=m]
[?def fd (\$a \$b) [\$m:floor-div \$a \$b]]
[?def fm (\$a \$b) [\$m:floor-mod \$a \$b]]
[?def all (\$p \$n) [?str \"{[\$fd \$p 2]} {[\$fd \$n 2]} {[\$fd \$p -2]} {[\$fd \$n -2]} {[\$fm \$p 2]} {[\$fm \$n 2]} {[\$fm \$p -2]} {[\$fm \$n -2]} {[\$fd 6 3]} {[\$fm -6 3]} {[+ [\$fd \$p 4] 1 [\$fd \$p 2]]} {[\$math-floor-div \$n 4]}\"]]
[?def main impure (\$p \$n) [?if [= [\$env:var-or-default 'NFD_ON' '0'] '1'] [then [\$all \$p \$n]] [else 'off']]]
[\$main 7 -7]
", ['', 'NFD_ON=1'], ["off", "'3 -4 -4 3 1 1 -1 -1 2 0 5 -2'"], true)
}

// MIN / -1 (floor-div's bigint answer, floor-mod's 0) and a zero divisor
// (an err, [?else]'s default) leave the native run: the walker's answers
fn test_floor_div_edges_answer_the_walkers() {
	nfd_check('edges', "
[?lib 'cx-stdlib/math' as=m]
[?def fd (\$a \$b) [\$m:floor-div \$a \$b]]
[?def fm (\$a \$b) [\$m:floor-mod \$a \$b]]
[?def main (\$a \$z) {q: [\$fd \$a -1], r: [\$fm \$a -1], z: [?else [\$fd 7 \$z] -1]}]
[\$main -9223372036854775808 0]
", [''], ['{q: 9223372036854775808, r: 0, z: -1}'], false)
}
