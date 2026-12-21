module main

import os
import testenv

// native_int_pow_test.v — the native backend answers [$pow A B] over two ints as the
// walker does: the exact int while it fits int64; a negative exponent (a float)
// or an overflow (a bigint) leaves the call to the compiled tree
// (cx-private#1997, DIVERGE-1: mandelbrot's byte packing was refused at
// call_b pow).
// walker == compiled == native.

const native_int_pow_program = '[?def f (\$k) [+ [\$pow 2 [- 8 \$k]] [\$pow 3 \$k] [\$pow -2 \$k] [\$pow 0 \$k]]]
[?def g (\$b \$e) [\$pow \$b \$e]]
[?for [in \$k [\$range 0 8]] [yield ([\$f \$k], [\$g 2 [* \$k 9]], [\$g -3 [+ \$k 37]], [\$g 7 [- \$k 4]], [\$g -2 63])]]'

fn nipow_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_int_pow_program)}')
}

fn test_the_native_backend_runs_pow_over_two_ints() {
	walker := nipow_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := nipow_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nipow_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nipow_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('refused') && it.contains(' at call_b pow'))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

// Part 2 (https://github.com/cx-home/cx-private/issues/2119 C1, piece P8): a power whose base
// is a literal power of two — mandelbrot's [$pow 2 [- 7 $k]], once per set pixel — is a
// shift in the generated C, not the square-and-multiply loop: 2^(m e) = 1 << (m e) while
// m e <= 62; a negative exponent or a larger one leaves the run as the loop's overflow did
// (CX_NATIVE_POW_SHIFT=0: the loop, the arm before). Answers equal the walker's at every
// exponent up to its last int (2^62, 4^31, 8^20, 16^15), one past it (a bigint) and below 0
// (a float), for bases 2, 4, 8 and 16, in both arms.
const nipow_shift_program = '[?def p2 (\$e) [\$pow 2 \$e]]
[?def p4 (\$e) [\$pow 4 \$e]]
[?def p8 (\$e) [\$pow 8 \$e]]
[?def p16 (\$e) [\$pow 16 \$e]]
[?def upto (\$m) [?for [in \$e [\$range 0 \$m]] [yield ([\$p2 \$e], [\$p4 [\$idiv \$e 2]], [\$p8 [\$idiv \$e 3]], [\$p16 [\$idiv \$e 4]])]]]
[?def byte (\$j) [\$sum [?for [in \$k [\$range 0 7]] [yield [?if [= [% [+ \$j \$k] 3] 0] [then [\$pow 2 [- 7 \$k]]] [else 0]]]]]]
[?def bytes (\$n) [?for [in \$j [\$range 0 \$n]] [yield [\$byte \$j]]]]
[\$upto 62]
[\$bytes 9]
([\$p2 63], [\$p4 32], [\$p8 21], [\$p16 16], [\$p2 -1], [\$p2 64], [\$p8 -2])'

fn nipow_shift_kept(home string) string {
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut all := ''
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(cdir, f)) or { '' }
		}
	}
	return all
}

fn nipow_shift_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(nipow_shift_program)}')
}

fn test_a_power_of_a_literal_power_of_two_is_a_shift() {
	walker := nipow_shift_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['1', '0'] {
		home := os.join_path(os.temp_dir(), 'cx_nipow_shift_${arm}_${os.getpid()}')
		os.mkdir_all(home) or { panic(err) }
		defer {
			os.rmdir_all(home) or {}
		}
		native := nipow_shift_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 CX_NATIVE_POW_SHIFT=${arm}')
		assert native.exit_code == 0, native.output
		lines := native.output.split_into_lines()
		refused := lines.filter(it.contains('refused') && it.contains(' at call_b pow'))
		assert refused.len == 0, 'arm ${arm} refused: ${refused}'
		assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'arm ${arm}: native ${native.output} vs walker ${walker.output}'
		kept := nipow_shift_kept(home)
		assert kept.len > 0, 'arm ${arm}: no generated C kept under ${home}'
		shifts := kept.count('/* cxn pow shift */')
		loops := kept.count('e_ >>= 1')
		if arm == '1' {
			assert shifts >= 1, 'arm 1: no pow shift in the generated C'
			assert loops == 0, 'arm 1: ${loops} square-and-multiply loops left in the generated C'
		} else {
			assert shifts == 0, 'arm 0: ${shifts} pow shifts (want the loop)'
			assert loops >= 1, 'arm 0: no square-and-multiply loop'
		}
	}
}
