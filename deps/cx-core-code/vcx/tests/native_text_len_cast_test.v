module main

import os
import testenv

// native_text_len_cast_test.v — cx-private#2047 (the cx pivots queries' date
// helpers): `[$string-length S]` runs on the compiled tree and in native code,
// and `[cast S :int]` of a text runs in native code, each with the walker's
// answer. On the merged head e81047d88 (core 4446158e) every TPC-H / H2O query
// built with `cx build --native` listed, under CX_NATIVE_STRICT=list,
// 'fell back at cb-isdate …: ran on the walker (no compiled tree)' (the
// compiled tree refused at `string-length`: 26 of the 37 queries) and q03 /
// q18 'fell back at cb-days …: ran on the compiled tree: refused at cast' (no
// native arm for a text cast to :int). Built with `cx build --native
// --native-only` each program writes an executable (no 'fell back' line), the
// executable answers the walker's answer under CX_NATIVE_STRICT=list, and
// CX_NATIVE=0 answers the same.

fn ntl_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn ntl_check(name string, src string, want string) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	assert walker.output.trim_space() == want, '${name} walker ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output.trim_space() == want, '${name} CX_NATIVE=0 ${interp.output}'
	if !ntl_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-ntl-${name}-${os.getpid()}')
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

// cb-isdate as the pivots queries write it: a text's length (characters, so
// 'héllo-wörd' is 10) and two one-character slices
fn test_string_length_of_a_text_runs_native() {
	ntl_check('isdate', "[?lib 'cx-stdlib/strings' as=cbs]
[?def isdate (\$s) [and [= [\$string-length \$s] 10] [= [\$cbs:slice \$s 5 5] '-'] [= [\$cbs:slice \$s 8 8] '-']]]
[?def main (\$a \$b \$c \$d) {a: [\$isdate \$a], b: [\$isdate \$b], c: [\$isdate \$c], d: [\$isdate \$d], n: [\$string-length \$c]}]
[\$main '1996-03-13' 'N' 'héllo-wörd' '1996/03/13']",
		"{a: true, b: false, c: false, d: false, n: 10}")
}

// cb-days as the pivots queries write it: a 'YYYY-MM-DD' text's days since
// 1970-01-01, its parts cast from text to :int
fn test_cast_of_a_text_to_int_runs_native() {
	ntl_check('days', "[?lib 'cx-stdlib/strings' as=cbs]
[?lib 'cx-stdlib/math' as=cbmath]
[?def days (\$s) [?let [= \$y0 [cast [\$cbs:slice \$s 1 4] :int]] [= \$m [cast [\$cbs:slice \$s 6 7] :int]] [= \$d [cast [\$cbs:slice \$s 9 10] :int]]
    [= \$y [?if [<= \$m 2] [then [- \$y0 1]] [else \$y0]]]
    [= \$era [\$cbmath:floor-div \$y 400]]
    [= \$yoe [- \$y [* \$era 400]]]
    [= \$doy [+ [\$cbmath:floor-div [+ [* 153 [?if [> \$m 2] [then [- \$m 3]] [else [+ \$m 9]]]] 2] 5] [- \$d 1]]]
    [= \$doe [- [+ [* \$yoe 365] [\$cbmath:floor-div \$yoe 4] \$doy] [\$cbmath:floor-div \$yoe 100]]]
  [- [+ [* \$era 146097] \$doe] 719468]]]
[?def main (\$a \$b \$c) {a: [\$days \$a], b: [\$days \$b], c: [\$days \$c]}]
[\$main '1970-01-01' '1996-03-13' '1998-12-01']",
		'{a: 0, b: 9568, c: 10561}')
}

// the text cast's other spellings the walker reads as an integer literal: a
// sign, leading zeros, a 0x / 0b prefix and '_' between digits, and the
// surrounding whitespace it trims — each the walker's int
fn test_cast_of_a_text_to_int_reads_every_integer_spelling() {
	ntl_check('spell', "[?def toint (\$s) [+ [cast \$s :int] 0]]
[?def main (\$a \$b \$c \$d \$e \$f \$g) {a: [\$toint \$a], b: [\$toint \$b], c: [\$toint \$c], d: [\$toint \$d], e: [\$toint \$e], f: [\$toint \$f], g: [\$toint \$g]}]
[\$main '+42' '-0007' '0x1F' '1_000' ' 12 ' '0b101' '-9223372036854775808']",
		'{a: 42, b: -7, c: 31, d: 1000, e: 12, f: 5, g: -9223372036854775808}')
}
