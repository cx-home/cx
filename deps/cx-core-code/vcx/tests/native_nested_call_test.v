module main

import os
import testenv

// native_nested_call_test.v — a def call with a def call among its arguments,
// met by the compiled tree's run of a body the native backend refused as a
// whole, runs as one native unit of its own (cx-private#1934, lever 6):
// binary-trees' stretch `[$check [$tree $stretch]]` in main ran as two native
// calls with the 2^18-node tree converted to walker nodes and back between
// them. Here line's body is refused natively (a FLOAT-stepped [$range] is the
// compiled tree's: cx-private#2046 item F lowered the int-stepped one, which
// made the whole body native and left no nested unit; [$floor] keeps the
// answers ints), so its `[$check [$tree $n]]` is the nested unit: walker ==
// native, the trace names the nested call answered natively, no argument is
// declined (no tree crosses the boundary), and the arithmetic is the walker's
// (check of a depth-6 tree is 127: the odd numbers to it sum to 4096; depth 8,
// 511 and 65536).

const native_nested_program = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]
[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]
[?def line (\$n) [\$floor [\$sum [\$range 1 [\$check [\$tree \$n]] 2.0]]]]
[?for [in \$n (6, 6, 6, 8)] [yield [\$line \$n]]]'

fn nnest_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_nested_program)}')
}

fn test_a_nested_def_call_runs_as_one_native_unit() {
	walker := nnest_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('4096') && walker.output.contains('65536'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_nnest_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nnest_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	// the fourth evaluation runs the unit (sync: hot at two runs, built at the third)
	assert lines.filter(it.starts_with('cx-native: nested call check answered natively')).len > 0, native.output
	// the tree never crosses the boundary: no argument of a native call is declined
	assert lines.filter(it.contains('argument 0 declined')).len == 0, native.output
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
