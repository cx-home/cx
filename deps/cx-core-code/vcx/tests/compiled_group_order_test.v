module main

import os
import testenv

// compiled_group_order_test.v — the compiled tree takes a comprehension's
// [group-by K] and [order-by K1 dir …] barriers (cx-private#1965, DIVERGE-1):
// k-nucleotide's frequency-table, `[group-by $m] [order-by $count desc $m desc]`,
// was refused whole at the ProgramForComp. As eval_for_buffered_frames: every
// frame flows to the barrier; order-by sorts the set stably by its keys (the
// walker's comparator, sort_keyed_frames); group-by partitions it in first-
// appearance order (the #1082 key images, the structural scan from the first
// key without one), each group its first frame with $count, $key and — read
// here — $group bound; the clauses after run per resulting frame. An err key
// leaves the run to the walker, whose answer is the comprehension's err. The
// answers equal the walker's (CX_COMPILED_DEFS=0) and no ProgramForComp is
// refused.

const group_order_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def freq (\$ms \$total) [?for [in \$m \$ms] [group-by \$m] [order-by \$count desc \$m desc] [yield [\$str:format "{} {:.3f}\\n" (\$m, [/ [* 100 \$count] \$total])]]]]
[?def counts (\$xs) [?for [in \$x \$xs] [group-by [% \$x 3]] [yield (\$key, \$count)]]]
[?def groups (\$xs) [?for [in \$x \$xs] [= \$y [* \$x 10]] [group-by [% \$x 2]] [yield (\$key, \$count, \$group)]]]
[?def sorted (\$xs) [?for [in \$x \$xs] [order-by \$x] [yield \$x]]]
[?def sorted2 (\$rows) [?for [in (\$a, \$b) \$rows] [order-by \$b desc \$a] [yield \$a]]]
[?def gthen (\$xs) [?for [in \$x \$xs] [where [> \$x 1]] [group-by \$x] [where [> \$count 1]] [yield (\$x, \$count)]]]
[?def errkey (\$xs) [?for [in \$x \$xs] [group-by [/ 12 \$x]] [yield (\$key, \$count)]]]
[?def nonstream (\$xs) [?for [in \$x \$xs] [group-by [\$str:upper \$x]] [order-by \$key] [yield (\$key, \$count)]]]
[?def outer (\$xs \$long) [?for [in \$x \$xs] [group-by \$x] [yield ([= \$key \$long], \$count)]]]
[?def empty (\$xs) [?for [in \$x \$xs] [group-by \$x] [yield \$count]]]
[?def mixedkeys (\$xs) [?for [in \$x \$xs] [group-by \$x] [yield (\$key, \$count)]]]
{f: [\$freq (\x27A\x27, \x27C\x27, \x27G\x27, \x27A\x27, \x27T\x27, \x27A\x27, \x27C\x27, \x27GG\x27, \x27T\x27, \x27T\x27) 10],
 c: [\$counts (1, 2, 3, 4, 5, 6, 7)],
 g: [\$groups (1, 2, 3, 4, 5)],
 s: [\$sorted (5, 3, 9, 1, 3)],
 s2: [\$sorted2 ((1, \x27b\x27), (2, \x27a\x27), (3, \x27b\x27), (4, \x27c\x27))],
 t: [\$gthen (1, 2, 2, 3, 3, 3, 4)],
 e: [\$empty ()], o: [\$outer (\x27a\x27, \x27b\x27, \x27a\x27) \x27a\x27],
 r: [?else [\$errkey (1, 2, 0, 3)] \x27refused\x27], n: [\$nonstream (\x27b\x27, \x27a\x27, \x27B\x27, \x27c\x27, \x27A\x27)],
 m: [\$mixedkeys (1, 1.0e0, \x27x\x27, 1, (1, 2), (1, 2), \x27x\x27)]}'

fn test_the_compiled_tree_takes_group_by_and_order_by() {
	cx := testenv.cx_bin()
	walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(group_order_program)}')
	assert walker.exit_code == 0, walker.output
	compiled := os.execute('CX_NATIVE=0 CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(group_order_program)}')
	assert compiled.exit_code == 0, compiled.output
	lines := compiled.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-compiled: refused') && it.contains('ProgramForComp'))
	assert refused.len == 0, 'a [group-by] / [order-by] comprehension was refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	assert walker.output.contains("f: ('T 30.000\\n', 'A 30.000\\n', 'C 20.000\\n', 'GG 10.000\\n', 'G 10.000\\n')"), walker.output
	assert walker.output.contains('s2: (4, 1, 3, 2)'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } != '' {
		dir := os.join_path(os.temp_dir(), 'cx_grp_${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync ${os.quoted_path(cx)} -e ${os.quoted_path(group_order_program)}')
		assert native.exit_code == 0 && native.output == walker.output, 'native ${native.output} vs walker ${walker.output}'
	}
}
