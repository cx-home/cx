module main

import os
import testenv

// native_seq_splice_test.v — the native backend takes a `(…)` / `[…]` literal
// with a [?splice E] item (cx-private#2046, census item G under #1934):
// binary-trees' `main` (`($stretch-line, [?splice [?map $depths … [par]]], …)`),
// mandelbrot's rows (`([?splice [?map … [par]]])`) and k-nucleotide's
// `main-lines` (`(1, 2, [?splice $wanted])`) were refused `at seq with a
// [?splice] item`. The answers equal CX_NATIVE=0's: the spliced value's members
// in order, an empty one adding none; a spliced sequence of sequences, of
// strings or of mixed shapes keeps the walker's members.

const splice_program = '[?def wanted (\$n) [\$range 3 \$n]]
[?def nums (\$n) (1, 2, [?splice [\$wanted \$n]])]
[?def total (\$n) [\$sum (1, 2, [?splice [\$wanted \$n]], 100)]]
[?def arrsp (\$n) [\$count [0, [?splice [\$range 1 \$n]], 9]]]
[?def rows (\$n) (0, [?splice [?map [\$range 1 \$n] [using [?fn (\$i) [* \$i \$i]]] [par]]], -1)]
[?def strs (\$n) ("a", [?splice [?map [\$range 1 \$n] [using [?fn (\$i) [?str "r{\$i}"]]]]], "z")]
[?def mixed (\$n) (0, [?splice [?map [\$range 1 \$n] [using [?fn (\$i) [?str "m{\$i}"]]]]], 2.5)]
[?def nested (\$n) (0, [?splice ([\$range 1 \$n], [\$range 1 2])])]
[?def twice (\$n) ([?splice [\$range 1 \$n]], [?splice [\$range \$n 1 -1]])]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$total \$i] [\$arrsp \$i] [\$count [\$rows [% \$i 7]]] [\$count [\$strs [% \$i 5]]] [\$count [\$twice [% \$i 6]]]]]] [init 0]]]
{go: [\$go 200], n: [\$nums 6], ne: [\$nums 2], t: [\$total 5], a: [\$arrsp 4], r: [\$rows 4], r0: [\$rows 0], s: [\$strs 3], m: [\$mixed 2], nest: [\$nested 3], tw: [\$twice 3], tw0: [\$twice 0]}'

fn splice_run_pair(prog string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nsplice_${os.getpid()}')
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

fn test_the_native_backend_takes_a_literal_with_a_splice_item() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := splice_run_pair(splice_program)
	lines := on.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native:') && it.contains('[?splice] item'))
	assert refused.len == 0, 'the native backend refused a literal with a [?splice] item: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains('n: (1, 2, 3, 4, 5, 6)'), on
	assert on.contains('ne: (1, 2)'), on
	assert on.contains('t: 115'), on
	assert on.contains('a: 6'), on
	assert on.contains('r: (0, 1, 4, 9, 16, -1)'), on
	assert on.contains('r0: (0, -1)'), on
	assert on.contains('tw: (1, 2, 3, 3, 2, 1)'), on
	assert on.contains('tw0: ()'), on
}
