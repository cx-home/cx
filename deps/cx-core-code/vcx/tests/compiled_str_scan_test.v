module main

import os
import testenv

// compiled_str_scan_test.v — the compiled tree takes [?str "… {hole} …"] and a
// [?to-sequence [?drop N [?scan …]]] (cx-private#1934 s2b): pi-digits' main,
// binary-trees' report defs, k-nucleotide's and regex-redux's lines were
// refused whole at the [?str] directive, fasta's letters at the [?scan] under
// [?drop] (the scan compiled only directly under [?to-sequence]). The answers
// are the walker's (CX_COMPILED_DEFS=0) exactly; a hole whose value is not a
// scalar leaves the def to the walker, which raises its refusal. A [?scan]
// anywhere else stays the walker's: its single reader reads it in place
// ([?reduce [?scan …]] at O(1) memory, single_reader_memory_test), where a
// compiled scan would materialize it — the `running` def below is refused.

const str_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?const table (("a", 0.27e0), ("c", 0.12e0), ("g", 0.12e0), ("t", 0.27e0))]
[?def report (\$trees \$depth \$checks) [?str "{\$trees}\\t trees of depth {\$depth}\\t check: {\$checks}"]]
[?def tens (\$digits \$n) [\$str:join [?for [in (\$i, \$ten) [?enumerate [?chunks 10 [\$str:split \$digits \x27\x27]]]] [yield [?str "{[\$str:pad-end [\$str:join \$ten \x27\x27] 10 \x27 \x27]}\\t:{[\$min ([* \$i 10], \$n)]}\\n"]]] \x27\x27]]
[?def kinds (\$f \$b \$a \$s) [?str "f={\$f} b={\$b} a={\$a} s={\$s} n={null} plain"]]
[?def cumulative (\$table) [?to-sequence [?drop 1 [?scan \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]]]
[?def running (\$xs) [?scan \$xs [using [?fn (\$acc \$x) [+ \$acc \$x]]] [init 0]]]
{report: [\$report 32 4 -32], tens: [\$tens "31415926535897932384626433832795028841971693993751058209749445923" 65], kinds: [\$kinds 2.5e0 true :atom "txt"], cumulative: [\$cumulative \$table], running: [\$running (1, 2, 3, 4)], count: [\$count [\$running (5, 6)]]}'

const left_program = '[?def bad (\$xs) [?str "items: {\$xs}"]]
{bad: [?else [\$bad (1, 2)] "refused"], ok: [\$bad 7]}'

fn run_str(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn answer_only(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

fn test_the_compiled_tree_takes_str_and_scan_as_values() {
	walker := run_str('CX_COMPILED_DEFS=0 CX_NATIVE=0', str_program)
	assert walker.exit_code == 0, walker.output
	compiled := run_str('CX_NATIVE=0 CX_NATIVE_TRACE=1', str_program)
	assert compiled.exit_code == 0, compiled.output
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('ProgramDirective str'))
	assert refused.len == 0, 'a [?str] def was refused by the compiled tree: ${refused}'
	scans := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('ProgramDirective scan'))
	assert scans.len == 1 && scans[0].contains('(xs)'), 'the bare [?scan] def (running) must stay the walker\'s, and only it: ${scans}'
	assert answer_only(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert compiled.output.contains('trees of depth 4'), compiled.output
	assert compiled.output.contains('3141592653\\t:10'), compiled.output
	assert compiled.output.contains('f=2.5e0 b=true a=atom s=txt n=null plain'), compiled.output
	assert compiled.output.contains('running: (0, 1, 3, 6, 10)'), compiled.output
	assert compiled.output.contains('cumulative: (2.7e-1, 3.9e-1, 5.1e-1, 7.8e-1)'), compiled.output
}

fn test_the_compiled_tree_leaves_a_non_scalar_hole_to_the_walker() {
	walker := run_str('CX_COMPILED_DEFS=0 CX_NATIVE=0', left_program)
	compiled := run_str('CX_NATIVE=0', left_program)
	assert compiled.exit_code == walker.exit_code, 'compiled ${compiled.output} vs walker ${walker.output}'
	assert answer_only(compiled.output) == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	// cx-core-code#202 (RULED: IDIOM-1): the collection hole renders its
	// compact image on both paths
	assert compiled.output.contains("bad: 'items: (1, 2)'"), compiled.output
	assert compiled.output.contains('ok: \'items: 7\''), compiled.output
}
