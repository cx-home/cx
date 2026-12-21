module main

import os
import testenv

// compiled_takewhile_dropwhile_test.v — the compiled backend takes a
// comprehension's [take-while P] and [drop-while P] clauses (cx-private#1965
// under #1934): k-nucleotide's `dna` ([drop-while [not [$str:starts-with $line
// '>THREE']]] then [take-while [not [$str:starts-with $line '>']]]) was refused
// whole (`cx-compiled: refused (fasta) at cx.ProgramForComp`). take-while ends
// the comprehension at the first candidate the predicate refuses; drop-while
// skips candidates while it holds and admits every later one, the predicate
// never read again. The answers equal CX_COMPILED_DEFS=0's.

const tw_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def third (\$lines) [?for [in \$line \$lines] [drop-while [not [\$str:starts-with \$line \x27>THREE\x27]]] [yield \$line]]]
[?def body (\$lines) [?for [in \$line [?drop 1 \$lines]] [take-while [not [\$str:starts-with \$line \x27>\x27]]] [yield \$line]]]
[?def dna (\$lines) [\$str:join [\$body [\$third \$lines]] \x27\x27]]
[?def mixed (\$xs) [?for [in \$x \$xs] [drop-while [< \$x 3]] [where [not [= \$x 5]]] [take-while [< \$x 8]] [yield [* \$x 10]]]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [\$concat [\$dna (\x27>ONE\x27, \x27aaa\x27, \x27>TWO\x27, \x27ccc\x27, \x27>THREE x\x27, \x27ggt\x27, \x27att\x27, \x27>FOUR\x27, \x27ttt\x27)] [?if [= [% \$i 50] 0] [then \$acc] [else \x27\x27]]]]] [init \x27\x27]]]
{go: [\$go 200], dna: [\$dna (\x27>ONE\x27, \x27aaa\x27, \x27>TWO\x27, \x27ccc\x27, \x27>THREE x\x27, \x27ggt\x27, \x27att\x27, \x27>FOUR\x27, \x27ttt\x27)], none: [\$dna (\x27>ONE\x27, \x27aaa\x27)], open: [\$dna (\x27>THREE\x27, \x27a\x27, \x27c\x27)], mixed: [\$mixed (1, 2, 3, 4, 5, 6, 7, 8, 9, 2)], mixed0: [\$mixed ()]}'

fn test_the_compiled_backend_takes_take_while_and_drop_while() {
	cx := testenv.cx_bin()
	off := os.execute('CX_COMPILED_DEFS=0 ${os.quoted_path(cx)} -e ${os.quoted_path(tw_program)}')
	assert off.exit_code == 0, off.output
	on :=
		os.execute('CX_NATIVE=0 CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(tw_program)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused')
		&& (it.contains('ProgramForComp') || it.contains('cx_element not')))
	assert refused.len == 0, 'the compiled backend refused take-while / drop-while / [not …]: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
	assert on.output.contains('dna: ggtatt'), on.output
	assert on.output.contains("none: ''"), on.output
	assert on.output.contains('open: ac'), on.output
	assert on.output.contains('mixed: (30, 40, 60, 70)'), on.output
	assert on.output.contains('mixed0: ()'), on.output
}
