module main

import os
import testenv

// compiled_to_array_test.v — the compiled tree takes [?to-array E] as it takes
// [?to-sequence E], answering the array marker (cx-private#1836 fasta lever):
// a def whose body built an array with [?to-array …] was refused whole
// (`cx-compiled: refused … at cx.ProgramDirective to-array`, CX_NATIVE_TRACE)
// and ran on the walker, so fasta's line generator ran 9x Python's time. The
// answers are the walker's (CX_COMPILED_DEFS=0) exactly.

const to_array_program = '[?def seeds (\$seed \$n) [?to-array [?scan [\$range 1 \$n] [using [?fn (\$s \$_) [% [+ [* \$s 3877] 29573] 139968]]] [init \$seed]]]]
[?def squares (\$n) [?to-array [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def again (\$a) [?to-array \$a]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [+ \$acc [\$last [\$seeds \$i 60]] [\$count [\$squares \$i]] [\$count [\$again [\$squares 3]]]]]] [init 0]]]
{go: [\$go 300], seeds: [\$seeds 42 3], again: [\$again [\$squares 4]]}'

fn run_cx(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(to_array_program)}')
}

fn test_the_compiled_tree_takes_to_array() {
	walker := run_cx('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := run_cx('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('to-array'))
	assert refused.len == 0, 'a [?to-array] def was refused by the compiled tree: ${refused}'
	answer := lines.filter(!it.starts_with('cx-'))
	assert answer.join('\n') == walker.output.trim_space(), 'compiled ${answer} vs walker ${walker.output}'
}
