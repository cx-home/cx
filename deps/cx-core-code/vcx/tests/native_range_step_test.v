module main

import os
import testenv

// native_range_step_test.v — the native backend takes `$range` as a value
// (two or three int arguments) and a generator over `[$range LO HI STEP]`
// (cx-private#2046, census item F under #1934): fasta's `line-starts`
// (`[$range 0 [- $n 1] 60]`) ran through the evaluator (`call_d line-starts
// through the evaluator (call_b range)`), binary-trees' `main` was refused at
// `[= $depths [$range $min-depth $deepest 2]]` (`refused (i) at call_b range`),
// and a generator over a stepped range was refused `at for_`. The answers
// equal CX_NATIVE=0's: inclusive ends, a step that does not land on HI stops
// short of it, a negative step counts down, a range whose direction
// disagrees with its step is empty. A zero step stays the walker's own
// CXER0100.

const range_step_program = '[?def starts (\$n) [\$range 0 [- \$n 1] 60]]
[?def plain (\$a \$b) [\$range \$a \$b]]
[?def squares (\$lo \$hi) [\$sum [?for [in \$d [\$range \$lo \$hi 2]] [yield [* \$d \$d]]]]]
[?def down (\$n) [\$sum [?for [in \$i [\$range \$n 1 -3]] [yield \$i]]]]
[?def depths (\$lo \$hi) [?let [= \$ds [\$range \$lo \$hi 2]] [\$sum [?for [in \$d \$ds] [yield [* 10 \$d]]]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$count [\$starts [* \$i 7]]] [\$count [\$plain \$i [* 2 \$i]]] [\$squares 4 [+ \$i 4]] [\$down \$i] [\$depths 4 [+ 4 [% \$i 9]]]]]] [init 0]]]
{go: [\$go 200], s: [\$starts 181], s0: [\$starts 0], p: [\$plain 3 6], pe: [\$plain 6 3], q: [\$squares 4 9], d: [\$down 10], de: [\$down 0], ds: [\$depths 4 10], dse: [\$depths 10 4]}'

// a zero step stays the walker's error
const range_zero_program = '[?def stepped (\$n \$s) [\$range 0 \$n \$s]]
[?def walk (\$n \$s) [\$sum [?for [in \$i [\$range 0 \$n \$s]] [yield \$i]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$count [\$stepped \$i 2]] [\$walk \$i 3]]]] [init 0]]]
{go: [\$go 200], zero: [?fallback [\$stepped 5 0] [recover-with \x27refused-zero\x27]], wzero: [?fallback [\$walk 5 0] [recover-with \x27refused-wzero\x27]]}'

fn range_run_pair(prog string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nrange_${os.getpid()}')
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

fn test_the_native_backend_takes_range_values_and_stepped_ranges() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := range_run_pair(range_step_program)
	lines := on.split_into_lines()
	refused := lines.filter((it.starts_with('cx-native: refused') && (it.contains('call_b range')
		|| it.contains('at for_'))) || (it.contains('through the evaluator') && it.contains('call_b range')))
	assert refused.len == 0, 'the native backend refused a range value or a stepped range: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains('s: (0, 60, 120, 180)'), on
	assert on.contains('s0: ()'), on
	assert on.contains('p: (3, 4, 5, 6)'), on
	assert on.contains('pe: ()'), on
	assert on.contains('q: 116'), on
	assert on.contains('d: 22'), on
	assert on.contains('de: 0'), on
	assert on.contains('ds: 280'), on
	assert on.contains('dse: 0'), on
}

fn test_a_zero_step_stays_the_walkers_error() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := range_run_pair(range_zero_program)
	lines := on.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains('zero: refused-zero'), on
	assert on.contains('wzero: refused-wzero'), on
}
