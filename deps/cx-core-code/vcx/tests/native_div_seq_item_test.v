module main

import os
import testenv

// native_div_seq_item_test.v — cx-private#2046 (k-nucleotide frequency-table):
// an int / int division written as an item of a `(…)` literal runs in native
// code with the walker's answer — the quotient when it is exact, else the
// float (`[/ 200 3]` is 6.666666666666667e1). The native '/' over two ints
// answered only the exact quotient and bailed on any other, so
// frequency-table's `[$str:format "{} {:.3f}\n" ($m, [/ [* 100 $count]
// $total])]` left native code on 2850b6a8 ('its native run bailed'). Built
// with `cx build --native --native-only` the program writes an executable (no
// 'fell back' line), the executable answers the walker's answer under
// CX_NATIVE_STRICT=list, and CX_NATIVE=0 answers the same.

fn ndq_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn ndq_check(name string, src string, want string) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	assert walker.output.trim_space() == want, '${name} walker ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output.trim_space() == want, '${name} CX_NATIVE=0 ${interp.output}'
	if !ndq_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-ndq-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)}")
	assert !run.output.contains('fell back'), '${name} strict run fell back: ${run.output}'
	assert run.exit_code == 0, '${name} strict run: ${run.output}'
	assert run.output.trim_space() == want, '${name} native ${run.output} vs walker ${want}'
}

// frequency-table's line: a k-mer and its percentage to three places, the
// division exact (b) or not (a, c); d prints an exact and an inexact quotient
// as they are
fn test_an_int_division_in_a_format_tuple_runs_native() {
	ndq_check('pct', "[?lib 'cx-stdlib/strings' as=str]
[?def pct (\$m \$count \$total) [\$str:format '{} {:.3f};' (\$m, [/ [* 100 \$count] \$total])]]
[?def main (\$n) {a: [\$pct 'GG' 2 \$n], b: [\$pct 'GT' 3 \$n], c: [\$pct 'A' 1 8], d: [\$str:format '{}|{}|{}' ('x', [/ [* 2 \$n] 3], [/ \$n 4])]}]
[\$main 3]",
		"{a: 'GG 66.667;', b: 'GT 100.000;', c: 'A 12.500;', d: 'x|2|7.5e-1'}")
}
