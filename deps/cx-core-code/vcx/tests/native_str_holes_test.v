module main

import os
import testenv

// native_str_holes_test.v — the native backend takes [?str "… {hole} …"] (the
// compiled tree's str_ kind) inside a native def (cx-private#1962, DIVERGE-1):
// k-nucleotide's `[?str "{$n}\t{$s}\n"]` and binary-trees' report lines were
// refused at str_. A string hole renders as its bytes, an int in decimal, a
// bool as true / false, a float as cx_format_float writes it (the evaluator's
// own function, called through ctx->fmtf: cx-private#1967), as
// render_str_hole_value renders them. The answers equal the walker's (CX_COMPILED_DEFS=0) and the
// compiled tree's (CX_NATIVE=0).

const str_programs = [
	// k-nucleotide's line over S[s]: an int hole, a tab, a string hole, a newline
	'[?lib \x27cx-stdlib/strings\x27 as=str]
[?def lines (\$xs) [?for [in \$s \$xs] [yield [?str "{[\$str:length \$s]}\\t{\$s}\\n"]]]]
{a: [\$lines (\x27GGT\x27, \x27\x27)], b: [\$lines (\x27GGTA\x27,)], c: [\$lines (\x27x\x27, \x27GGTATTTTAATT\x27)], d: [\$lines (\x27GGTATTTTAATTTATAGT\x27, \x27\x27, \x27a\x27)]}',
	// ints of every sign and size (the i64 extremes), bools, empty holes side by side, no literal at all
	'[?def r (\$n)
  [?for [in \$i [\$range 1 \$n]]
    [yield [?str "{[- 0 [* \$i 1000003]]}|{[* \$i 7]}|{0}|{[= [% \$i 2] 0]}|{\x27\x27}{\x27\x27}|{[- -9223372036854775807 1]}|{9223372036854775807}"]]]]
[?def bare (\$n) [?for [in \$i [\$range 1 \$n]] [yield [?str "{\$i}{\$i}"]]]]
{a: [\$r 1], b: [\$r 2], c: [\$r 3], d: [\$r 4], e: [\$bare 12]}',
]

// a float hole (cx-private#1967): cx_format_float's text through ctx->fmtf —
// fractions, integral floats, -0.0, the large and the tiny
const str_float_program = '[?def f (\$n) [?for [in \$i [\$range 1 \$n]] [yield [?str "{[/ [cast \$i :float] 4.0e0]}|{[* [cast \$i :float] -0.0e0]}|{[* [cast \$i :float] 1.0e300]}|{[/ 1.0e0 [* [cast \$i :float] 3.0e0]]}|{[+ 0.1e0 0.2e0]}|{[/ [cast \$i :float] 1.0e9]}"]]]]
{a: [\$f 1], b: [\$f 2], c: [\$f 3], d: [\$f 8]}'

fn run3(cx string, dir string, prog string) (os.Result, os.Result, os.Result) {
	walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	compiled := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	return walker, compiled, native
}

fn test_the_native_backend_takes_str_holes() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_str_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, prog in str_programs {
		walker, compiled, native := run3(cx, dir, prog)
		assert walker.exit_code == 0, 'program ${i}: ${walker.output}'
		assert compiled.exit_code == 0 && compiled.output == walker.output, 'program ${i}: compiled ${compiled.output} vs walker ${walker.output}'
		lines := native.output.split_into_lines()
		refused := lines.filter(it.starts_with('cx-native: refused') && it.contains('str_'))
		assert refused.len == 0, 'program ${i}: the native backend refused str_: ${refused}'
		assert native.exit_code == 0, native.output
		assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'program ${i}: native ${native.output} vs walker ${walker.output}'
		assert lines.any(it.starts_with('cx-native: ') && it.contains('/cx-native/')), 'program ${i}: the native backend never loaded a function: ${native.output}'
	}
	walker, compiled, native := run3(cx, dir, str_float_program)
	assert walker.exit_code == 0 && compiled.output == walker.output, '${compiled.output} vs ${walker.output}'
	lines := native.output.split_into_lines()
	assert !lines.any(it.starts_with('cx-native: refused') && it.contains('str_')), native.output
	assert lines.any(it.starts_with('cx-native: ') && it.contains('/cx-native/')), 'the float-hole def never loaded natively: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), native.output
}
