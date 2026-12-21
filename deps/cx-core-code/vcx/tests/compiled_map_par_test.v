module main

import os
import testenv

// compiled_map_par_test.v — the compiled tree takes [?map SOURCE [using F]
// [par]] as a value (cx-private#1965, DIVERGE-1): k-nucleotide's and
// regex-redux's mains (a [?fn] over their jobs) and binary-trees' (a partial
// [$depth-line $deepest _]) were refused whole at the directive. The lambda is
// built as eval_fn builds it — its captures read from the compiled body's
// slots — and a partial as build_partial_value builds it; then the walker's own
// par_map runs it, so the answer is the walker's eager iterator, source order
// always. An item that raises rides as an err member, as on the walker.
// The answers equal the walker's (CX_COMPILED_DEFS=0) with no
// `ProgramDirective map` refusal.

const map_par_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def line (\$deepest \$d) [?str "{\$d} of {\$deepest}"]]
[?def jobs (\$letters \$xs) [\$str:join [?map \$xs [using [?fn (\$job) [?match \$job [case _::int [* \$job [\$count \$letters]]] [else [\$concat \$job \x27:\x27 [\$str:join \$letters \x27\x27]]]]]] [par]] \x27,\x27]]
[?def lines (\$n) [\$str:join [?map [\$range 1 \$n] [using [\$line \$n _]] [par]] \x27;\x27]]
[?def nested (\$xs) [?to-sequence [?map \$xs [using [?fn (\$x) [\$count [?for [in \$y \$xs] [where [<= \$y \$x]] [yield \$y]]]]] [par] [ordered]]]]
[?def plain (\$xs) [?to-sequence [?map \$xs [using [?fn (\$x) [* \$x \$x]]] [par]]]]
[?def boom (\$xs) [?to-sequence [?map \$xs [using [?fn (\$x) [/ 10 \$x]]] [par]]]]
{j: [\$jobs (\x27a\x27, \x27c\x27) (1, 2, \x27GGT\x27, \x27x\x27)], l: [\$lines 4], n: [\$nested (3, 1, 2)], p: [\$plain (1, 2, 3, 4, 5, 6, 7, 8, 9, 10)], e: [\$plain ()],
 b: [\$boom (1, 0, 2)]}'

fn test_the_compiled_tree_takes_map_par() {
	cx := testenv.cx_bin()
	walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(map_par_program)}')
	compiled := os.execute('CX_NATIVE=0 CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(map_par_program)}')
	// the err member makes both answers an error value (exit 1), the same one
	assert compiled.exit_code == walker.exit_code, 'compiled ${compiled.output} vs walker ${walker.output}'
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('ProgramDirective map'))
	assert refused.len == 0, 'a [?map … [par]] def was refused by the compiled tree: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert walker.output.contains('p: (1, 4, 9, 16, 25, 36, 49, 64, 81, 100)'), walker.output
	assert walker.output.contains("b: (10, [err code=cx-err:CXER0101 message='division by zero'"), walker.output
}
