module main

import os
import testenv

// native_enumerate_chunks_test.v — cx-private#2046 (pi-digits main): a [?for]
// whose ($i, $x) generator walks [?enumerate [?chunks N S]] runs in native
// code — the slices of N items with the trailing partial slice, each with its
// index from 1. pi-digits' main walks [?enumerate [?chunks 10 [$str:split …
// '']]]; on core 2850b6a8 the [?chunks …] stayed the generator's source
// expression, an opaque value to native code, and the def fell back:
// 'refused at for_ over o'. A plain generator over [?chunks N S] already ran
// native (CForStep.chunk). Built with `cx build --native --native-only` the
// program writes an executable (no 'fell back' line), the executable answers
// the walker's answer under CX_NATIVE_STRICT=list, and CX_NATIVE=0 answers
// the same.

fn nec_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn nec_check(name string, src string, want string) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	assert walker.output.trim_space() == want, '${name} walker ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output.trim_space() == want, '${name} CX_NATIVE=0 ${interp.output}'
	if !nec_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-nec-${name}-${os.getpid()}')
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

// pi-digits.cx:27 — the letters of a string in slices of 3, each slice joined,
// padded and numbered
fn test_an_enumerated_chunks_of_split_letters_runs_native() {
	nec_check('pi', "[?lib 'cx-stdlib/strings' as=str]
[?def main (\$s \$n) [\$str:join [?for [in (\$i, \$ten) [?enumerate [?chunks 3 [\$str:split \$s '']]]]
  [yield [?str \"{[\$str:pad-end [\$str:join \$ten ''] 3 '.']}:{[\$min ([* \$i 3], \$n)]};\"]]] '']]
[\$main 'abcdefgh' 8]",
		"'abc:3;def:6;gh.:8;'")
}

// the same over ints, the slice size a parameter: each slice summed
fn test_an_enumerated_chunks_of_ints_runs_native() {
	nec_check('ints', '[?def main (\$xs \$k) [?for [in (\$i, \$c) [?enumerate [?chunks \$k \$xs]]] [yield [+ [* 100 \$i] [\$sum \$c]]]]]
[\$main (5, 6, 7, 8, 9) 2]',
		'111\n215\n309')
}
