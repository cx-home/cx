module main

import os
import testenv

// native_for_zip_test.v — the native backend takes a generator `($a, $b)` over
// `[?zip X Y]` of two native sequences (cx-private#2046, census item E under
// #1934): spectral-norm's `dot` (`[$sum [?for [in ($a, $b) [?zip $x $y]]
// [yield [* $a $b]]]]`) was refused `at for_` and ran through the evaluator.
// The answers equal CX_NATIVE=0's: the pairs stop at the shorter source, an
// empty source yields none, items of floats, ints and strings alike. A [$sum]
// of no float yields or of an empty float sequence is the walker's int 0, not
// 0.0 (de, fe, fae: an empty float sum is left to the walker).

const zip_program = '[?def dot (\$x \$y) [\$sum [?for [in (\$a, \$b) [?zip \$x \$y]] [yield [* \$a \$b]]]]]
[?def fsum (\$x) [\$sum [?for [in \$a \$x] [yield [* \$a 2.0e0]]]]]
[?def asum (\$x) [\$sum \$x]]
[?def vec (\$n) [?for-array [in \$i [\$range 1 \$n]] [yield [* 1.0e0 \$i]]]]
[?def ints (\$n) [?for [in \$i [\$range 1 \$n]] [yield \$i]]]
[?def idot (\$n \$m) [\$sum [?for [in (\$a, \$b) [?zip [\$ints \$n] [\$ints \$m]]] [yield [* \$a \$b]]]]]
[?def pairs (\$n) [?for [in (\$a, \$b) [?zip [\$ints \$n] [?for [in \$i [\$range 1 \$n]] [yield [?str "s{\$i}"]]]]] [yield [?str "{\$a}{\$b}"]]]]
[?def fgo (\$k) [?reduce [\$ints \$k] [using [?fn (\$acc \$i) [+ \$acc [\$dot [\$vec \$i] [\$vec [+ \$i 1]]] [\$fsum [\$vec \$i]] [\$asum [\$vec \$i]]]]] [init 0.0e0]]]
[?def go (\$k) [?reduce [\$ints \$k] [using [?fn (\$acc \$i) [+ \$acc [\$idot \$i [+ \$i 3]] [\$idot [+ \$i 2] \$i] [\$count [\$pairs [% \$i 5]]]]]] [init 0]]]
{go: [\$go 200], fgo: [\$fgo 100], d: [\$dot [\$vec 5] [\$vec 5]], dr: [\$dot [\$vec 3] [\$vec 5]], de: [\$dot [\$vec 0] [\$vec 4]], i: [\$idot 4 6], p: [\$pairs 3], p0: [\$pairs 0], f: [\$fsum [\$vec 3]], fe: [\$fsum [\$vec 0]], fa: [\$asum [\$vec 4]], fae: [\$asum [\$vec 0]]}'

fn zip_run_pair(prog string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nzip_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	return off.output, on.output
}

fn test_the_native_backend_takes_a_pair_generator_over_zip() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := zip_run_pair(zip_program)
	lines := on.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native:') && (it.contains('at for_')
		|| (it.contains('through the evaluator') && it.contains('for_'))))
	assert refused.len == 0, 'the native backend refused a pair generator over zip: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains('go: 272033800'), on
	assert on.contains('fgo: 9.18595e6'), on
	assert on.contains('d: 5.5e1'), on
	assert on.contains('dr: 1.4e1'), on
	assert on.contains('de: 0'), on
	assert on.contains('i: 30'), on
	assert on.contains("p: ('1s1', '2s2', '3s3')"), on
	assert on.contains('p0: ()'), on
	assert on.contains('f: 1.2e1'), on
	assert on.contains('fe: 0,'), on
	assert on.contains('fa: 1.0e1'), on
	assert on.contains('fae: 0}'), on
}
