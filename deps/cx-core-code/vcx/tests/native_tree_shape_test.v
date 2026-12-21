module main

import os
import testenv

// native_tree_shape_test.v — the native backend takes the recursive tree shape
// (cx-private#1963, DIVERGE-1): binary-trees' `tree` ([] and [[$tree $d],
// [$tree $d]]) was refused at its `[]` leaf (`refused (i) at lit`) and `check`
// ([?match $node [case [$left, $right] …] [else 1]]) at its argument (`an
// argument outside the native shapes`). A tree is an array whose every item is a
// tree, the empty array included; an array literal of trees is a tree; an array
// pattern of N binders over an array or a tree tests the size and binds the
// items. The answers equal the walker's (CX_COMPILED_DEFS=0) and the compiled
// tree's (CX_NATIVE=0).

const tree_program = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]
[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]
[?def lop (\$node) [?match \$node [case [\$l, \$r] \$l] [case [] [[], []]] [else \$node]]]
[?def shape (\$n) [?for [in \$i [\$range 0 \$n]] [yield [\$check [\$tree \$i]]]]]
{s: [\$shape 7], a: [\$check [\$tree 5]], b: [\$check [\$tree 3]], c: [\$check [\$tree 4]], l: [\$lop [\$tree 2]], m: [\$lop [\$tree 0]], n: [\$lop [\$tree 1]], t: [\$tree 2]}'

fn test_the_native_backend_takes_the_tree_shape() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_tree_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(tree_program)}')
	assert walker.exit_code == 0, walker.output
	compiled := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(tree_program)}')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(tree_program)}')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused'))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	assert lines.any(it.starts_with('cx-native: ') && it.contains('/cx-native/')), 'no native function loaded: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert walker.output.contains('s: (1, 3, 7, 15, 31, 63, 127, 255)'), walker.output
}
