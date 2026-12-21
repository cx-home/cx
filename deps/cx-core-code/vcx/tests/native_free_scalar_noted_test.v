module main

import os
import testenv

// native_free_scalar_noted_test.v — cx-examples#302: a native function reads a
// scalar free name of its defining scope (sql-roundtrips' key-of and its
// [?const] rows) from the value noted when the function was signed, while the
// scope's write count (Scope.gen) is the one noted, instead of a map lookup
// and a conversion on every call. A [?const] is single-assignment
// (spec/03-approved/core/code.md §12.3.3), so every call reads the value the
// const was bound to (§12.5.2): walker == compiled == native.

const noted_program = '[?const rows 10000]
[?def key-of (\$i) [\$string [+ 1 [% [* \$i 7919] \$rows]]]]
([\$count [?for [in \$i [\$range 1 3000]] [where [= [\$key-of \$i] [\$string [+ 1 [% [* \$i 7919] 10000]]]]] [yield \$i]]],
 [\$key-of 1], [\$key-of 2], [\$key-of 3000])'

const noted_want = "(3000, '7920', '5839', '7001')"

fn noted_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(noted_program)}')
}

fn test_a_native_function_reads_its_scalar_consts_from_the_noted_values() {
	walker := noted_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.trim_space() == noted_want, walker.output
	compiled := noted_run('CX_NATIVE=0')
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output.trim_space() == noted_want, 'compiled ${compiled.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nfsn_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := noted_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	// key-of ran native, its [?const] rows passed from the noted value
	assert lines.any(it.starts_with('cx-native: ran ')), native.output
	assert lines.any(it == 'cx-native: free 0 rows noted'), native.output
	assert lines.filter(!it.starts_with('cx-')).join('\n') == noted_want, 'native ${native.output}'
}
