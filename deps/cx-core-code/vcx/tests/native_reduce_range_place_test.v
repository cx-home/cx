module main

import os
import testenv

// native_reduce_range_place_test.v — a [?reduce] over an int range walks the
// range in place for a stepped range ([$range LO HI STEP]) and for a call of
// a pure def whose body is the range (fasta's `[$line-starts $n]` =
// `[$range 0 [- $n 1] 60]`), as it already did for a direct two-argument
// [$range LO HI]. Before, both were generated as the range's value: an array
// of every item (fasta 25,000,000: 10 n / 60 ints across the three
// sequences, ~33 MB of a 41.6 MB peak against Go's 4.7;
// https://github.com/cx-home/cx-private/issues/2052 clause 1). The generated
// code holds no range array (the value arm's `(1LL << 28)` cap is its mark),
// and the answers equal CX_NATIVE=0's: inclusive ends, a step that does not
// land on HI stops short of it, a negative step counts down, a range whose
// direction disagrees with its step is empty, a zero step stays the walker's
// CXER0100.

const reduce_range_program = '[?def starts (\$n) [\$range 0 [- \$n 1] 60]]
[?def tally (\$n) [?reduce [\$starts \$n] [using [?fn (\$acc \$at) [+ \$acc [% \$at 7]]]] [init 0]]]
[?def stride (\$lo \$hi \$s) [?reduce [\$range \$lo \$hi \$s] [using [?fn (\$acc \$x) [% [+ [* \$acc 3] \$x] 1000003]]] [init 1]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$tally [* \$i 37]] [\$stride \$i [* 5 \$i] 3] [\$stride [* 5 \$i] \$i -4] [\$stride \$i 0 2]]]] [init 0]]]
{go: [\$go 200], t: [\$tally 181], t0: [\$tally 0], up: [\$stride 1 10 3], dn: [\$stride 10 1 -4], e: [\$stride 5 1 2], z: [?fallback [\$stride 1 5 0] [recover-with \x27refused-zero\x27]]}'

fn test_a_fold_over_a_stepped_or_def_range_walks_it_in_place() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nrrp_${os.getpid()}')
	emit := os.join_path(dir, 'emit')
	os.mkdir_all(emit) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := reduce_range_program
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_EMIT=${os.quoted_path(emit)} CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
	assert on.output.contains('t: 10'), on.output
	assert on.output.contains('t0: 0'), on.output
	assert on.output.contains('up: 175'), on.output
	assert on.output.contains('dn: 137'), on.output
	assert on.output.contains('e: 1'), on.output
	assert on.output.contains('z: refused-zero'), on.output
	cs := os.ls(emit) or { []string{} }
	mut nc := 0
	mut held := []string{}
	for f in cs {
		// the folds' moduli as the unit spells them: (t) % (((int64_t)1000003LL))
		if !f.ends_with('.c') {
			continue
		}
		src := os.read_file(os.join_path(emit, f)) or { '' }
		if !src.contains('1000003LL') && !src.contains('((int64_t)7LL)') {
			continue
		}
		nc++
		if src.contains('(1LL << 28)') {
			held << f
		}
	}
	assert nc > 0, 'no generated unit holds the folds: ${cs} ${on.output}'
	assert held.len == 0, 'a fold over a range made the range an array first: ${held}'
}
