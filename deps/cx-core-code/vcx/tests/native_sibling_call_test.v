module main

import os
import testenv

// native_sibling_call_test.v — a recursive pure def called from native code
// runs as a sibling C function of the caller's unit (cx-private#2006):
// binary-trees' depth line checks trees it builds, and neither tree nor check
// goes through the evaluator, so no tree is converted to nodes and back at a
// call. A sibling whose answer is a number releases what its arguments built.
// walker == native.

const native_sibling_program = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]
[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]
[?def line (\$depth \$n) [\$sum [?for [in \$_ [\$range 1 \$n]] [yield [\$check [\$tree \$depth]]]]]]
[?for [in \$d [\$range 1 6]] [yield ([\$line \$d 40], [\$check [\$tree \$d]])]]'

fn nsib_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_sibling_program)}')
}

fn test_a_recursive_def_runs_as_a_sibling_function() {
	walker := nsib_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nsib_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := nsib_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: sibling tree')).len > 0, native.output
	assert lines.filter(it.starts_with('cx-native: sibling check')).len > 0, native.output
	// neither tree nor check crosses the boundary through the evaluator (no tree converted out and back per call)
	evaluated := lines.filter(it.starts_with('cx-native: call_d tree') || it.starts_with('cx-native: call_d check'))
	assert evaluated.len == 0, 'a tree-shaped call went through the evaluator: '
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
