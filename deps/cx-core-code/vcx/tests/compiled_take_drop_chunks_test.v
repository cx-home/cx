module main

import os
import testenv

// compiled_take_drop_chunks_test.v — the compiled tree takes [?take N S],
// [?drop N S] and [?chunks N S] as values (cx-private#1934 s2b): fasta's
// `letters` ([?to-sequence [?drop 1 [?scan …]]]) and `main`
// ([?to-sequence [?take [* 2 $n] …]]) and pi-digits' `main`
// ([?enumerate [?chunks 10 …]] as a pair-pattern source) were refused whole
// (`cx-compiled: refused … at cx.ProgramDirective drop|take|chunks`,
// CX_NATIVE_TRACE) and ran on the walker, so `cx build --native` linked
// nothing for five of the six evaluator-only Benchmarks Game programs. The
// answers are the walker's (CX_COMPILED_DEFS=0) exactly, including the
// cases the compiled tree leaves to the walker: a negative count, an err
// count, a lazy source.

// fasta's two defs and pi-digits' main, in their shapes
const iter_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?const table (("a", 0.27e0), ("c", 0.12e0), ("g", 0.12e0), ("t", 0.27e0))]
[?def cumulative (\$table) [?to-sequence [?drop 1 [?scan \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]]]
[?def repeat (\$n \$alu) [?to-sequence [?take [* 2 \$n] [\$str:split [\$str:repeat \$alu 3] \x27\x27]]]]
[?def tens (\$digits) [\$str:join [?for [in (\$i, \$ten) [?enumerate [?chunks 10 [\$str:split \$digits \x27\x27]]]] [yield [?str "{[\$str:join \$ten \x27\x27]}:{\$i}\\n"]]] \x27\x27]]
[?def heads (\$n \$xs) [?take \$n \$xs]]
[?def tails (\$n \$xs) [?drop \$n \$xs]]
[?def rows (\$n \$xs) [?chunks \$n \$xs]]
{cumulative: [\$cumulative \$table],
 repeat: [\$repeat 4 "GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCA"],
 tens: [\$tens "31415926535897932384626433832795028841971693993751058209749445923"],
 heads: [\$heads 2 (1, 2, 3, 4, 5)], heads-all: [\$heads 9 (1, 2, 3)], heads-none: [\$heads 0 (1, 2, 3)],
 tails: [\$tails 2 (1, 2, 3, 4, 5)], tails-all: [\$tails 9 (1, 2, 3)], tails-none: [\$tails 0 (1, 2, 3)],
 rows: [\$rows 2 (1, 2, 3, 4, 5)], rows-one: [\$rows 9 (1, 2, 3)],
 empty: [\$heads 3 ()], empty-rows: [\$rows 3 ()]}'

// the shapes the compiled tree leaves to the walker: a negative count (the
// walker refuses), a zero chunk (the walker refuses), an err count (the err
// is the answer), a lazy source (an open range: the walker's bounded pull)
const left_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def heads (\$n \$xs) [?take \$n \$xs]]
[?def rows (\$n \$xs) [?chunks \$n \$xs]]
[?def lazy (\$n) [?to-sequence [?take \$n [\$range 1 1000000000]]]]
[?def bad (\$n) [?take [\$str:to-number "x"] (1, 2, 3)]]
{lazy: [\$lazy 3], neg: [?else [\$heads -1 (1, 2)] "refused"], zero: [?else [\$rows 0 (1, 2)] "refused"], bad: [?else [\$bad 1] "err"]}'

fn run_iter(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn refused_lines(out string) []string {
	return out.split_into_lines().filter(it.starts_with('cx-compiled: refused')
		&& (it.contains('ProgramDirective take') || it.contains('ProgramDirective drop')
		|| it.contains('ProgramDirective chunks')))
}

fn answer_lines(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

fn test_the_compiled_tree_takes_take_drop_chunks_as_values() {
	walker := run_iter('CX_COMPILED_DEFS=0 CX_NATIVE=0', iter_program)
	assert walker.exit_code == 0, walker.output
	compiled := run_iter('CX_NATIVE=0 CX_NATIVE_TRACE=1', iter_program)
	assert compiled.exit_code == 0, compiled.output
	refused := refused_lines(compiled.output)
	assert refused.len == 0, 'a [?take]/[?drop]/[?chunks] def was refused by the compiled tree: ${refused}'
	assert answer_lines(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	// the answers themselves, so a walker change does not hide a drift
	assert compiled.output.contains('heads: (1, 2)'), compiled.output
	assert compiled.output.contains('tails: (3, 4, 5)'), compiled.output
	assert compiled.output.contains('rows: ((1, 2), (3, 4), (5))'), compiled.output
	assert compiled.output.contains('3141592653:1'), compiled.output
}

fn test_the_compiled_tree_leaves_the_walker_its_refusals() {
	walker := run_iter('CX_COMPILED_DEFS=0 CX_NATIVE=0', left_program)
	compiled := run_iter('CX_NATIVE=0', left_program)
	assert compiled.exit_code == walker.exit_code, 'compiled ${compiled.output} vs walker ${walker.output}'
	assert answer_lines(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert compiled.output.contains('lazy: (1, 2, 3)'), compiled.output
	assert compiled.output.contains('neg: refused'), compiled.output
	assert compiled.output.contains('zero: refused'), compiled.output
}
