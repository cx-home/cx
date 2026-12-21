module main

import os
import testenv

// compiled_zip_test.v — the compiled tree takes [?zip S1 S2 …] as a value
// (cx-private#1934 s2c): fasta's `rows` ([?to-sequence [?zip $cumulative
// [?for …]]]), k-nucleotide's, regex-redux's and reverse-complement's pairs
// were refused whole at the directive. The tuples are the walker's
// (CX_COMPILED_DEFS=0) exactly: the n-ary stepper stops at the shortest
// source. A lazy source (an open range), an err source or the spread form
// leaves the def to the walker, which keeps its demand-driven zip and its
// own refusals.

const zip_program = '[?const table (("a", 0.27e0), ("c", 0.12e0), ("g", 0.12e0), ("t", 0.27e0))]
[?def rows (\$table) [?to-sequence [?zip [?to-sequence [?drop 1 [?scan \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]] [?for [in \$row \$table] [yield [\$nth \$row 1]]]]]]
[?def pairs (\$xs \$ys) [?for [in (\$x, \$y) [?zip \$xs \$ys]] [yield [* \$x \$y]]]]
[?def triples (\$a \$b \$c) [?to-sequence [?zip \$a \$b \$c]]]
[?def first-letter (\$draws \$rows) [?for [in \$r \$draws] [yield [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]]]
{rows: [\$rows \$table], pairs: [\$pairs (1, 2, 3, 4) (10, 20, 30)], triples: [\$triples (1, 2) ("x", "y", "z") (true, false)], letters: [\$first-letter (0.1e0, 0.3e0, 0.5e0, 0.99e0) [\$rows \$table]], empty: [\$count [\$triples () (1, 2) (3,)]]}'

const left_program = '[?def open (\$xs) [?for [in (\$i, \$x) [?zip [\$range 1 1000000000] \$xs]] [yield [* \$i \$x]]]]
[?def one (\$xs) [?to-sequence [?zip \$xs]]]
{open: [\$open (5, 6, 7)], one: [?else [\$one (1, 2)] "refused"]}'

fn run_zip(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn answer_only(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

fn test_the_compiled_tree_takes_zip_as_a_value() {
	walker := run_zip('CX_COMPILED_DEFS=0 CX_NATIVE=0', zip_program)
	assert walker.exit_code == 0, walker.output
	compiled := run_zip('CX_NATIVE=0 CX_NATIVE_TRACE=1', zip_program)
	assert compiled.exit_code == 0, compiled.output
	refused := compiled.output.split_into_lines().filter(it.starts_with('cx-compiled: refused')
		&& it.contains('ProgramDirective zip'))
	assert refused.len == 0, 'a [?zip] def was refused by the compiled tree: ${refused}'
	assert answer_only(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert compiled.output.contains('pairs: (10, 40, 90)'), compiled.output
	assert compiled.output.contains('triples: ((1, x, true), (2, y, false))'), compiled.output
	assert compiled.output.contains('letters: (a, c, g, ())'), compiled.output
	assert compiled.output.contains('empty: 0'), compiled.output
}

fn test_the_compiled_tree_leaves_a_lazy_or_one_source_zip_to_the_walker() {
	walker := run_zip('CX_COMPILED_DEFS=0 CX_NATIVE=0', left_program)
	compiled := run_zip('CX_NATIVE=0 CX_NATIVE_TRACE=1', left_program)
	assert compiled.exit_code == walker.exit_code, 'compiled ${compiled.output} vs walker ${walker.output}'
	assert answer_only(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert compiled.output.contains('open: (5, 12, 21)'), compiled.output
	assert compiled.output.contains('one: refused'), compiled.output
	refused := compiled.output.split_into_lines().filter(it.starts_with('cx-compiled: refused')
		&& it.contains('ProgramDirective zip'))
	assert refused.len >= 1 && refused.any(it.contains('(xs)')), 'the one-source [?zip] def must stay the walker\'s (the walker refuses it): ${refused}'
}
