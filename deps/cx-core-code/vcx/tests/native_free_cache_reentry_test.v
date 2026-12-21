module main

import os
import testenv

// native_free_cache_reentry_test.v — cx-core-code#173: a recursive def whose
// [?for] runs native (the def itself stays on the compiled tree) calls the def
// back through the host for each item; the nested call's native [?for] reads
// another value through the same free-name cache entry. The nested call must
// not free the conversion the outer loop is still reading: before the fix the
// outer loop read the nested [] conversion's item count, 0, and an array was
// cut after its first empty-array item (cx-examples' make convert wrote
// [[1, 2], [3], [], [4, 5, 6]] as [[1, 2], [3], []]).
// walker == compiled == native; the program is conformance/stdlib/array.cxd's
// array-empty-item-then-more with one guard (cx-examples#249, RULING box-2 00:35 ET 11-13 on
// cx-examples#249): lit first matches [case <bigint literal>] against an element taken from a
// sequence ([$first $guard]). The compiled match judges no bigint literal pattern
// (structural_match answers .not_applicable for every literal kind but int / float / string /
// bool / atom, whatever the subject), so it hands lit's every run to the walker. So lit stays
// a compiled def whose runs fall to the walker, and its [?for] goes native and nests, by the
// program's own construction. The guard lost its reach twice before: with the compact array
// value the match decided [case _::array] / [case _::null] on an array (11-13), and with
// cx-core-code#413 P3 (bb3647063) the tree takes [$first] of a sequence, so the old guard
// [case _::null] stayed compiled, lit's tree tried native, refused, and no native [?for] ran
// (cx-private#2181; re-cut DESIGNED (a) by the core keeper 15:30 ET 12-14). The pattern's
// kind, not the subject's, is now what keeps the match off the compiled tree.

const reentry_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?const guard ([walk], [walk])]
[?def lit (\$v) [?match [\$first \$guard] [case 123456789012345678901234567890 \x27never\x27] [else [?match \$v
  [case _::array [?match [\$first \$v] [case _::null \x27null-led\x27] [else [\$concat \x27[\x27 [\$str:join [?for [in \$x \$v] [yield [\$lit \$x]]] \x27, \x27] \x27]\x27]]]]
  [else [\$string \$v]]]]]]
[?def leaves (\$v) [?match \$v
  [case _::array [?match [\$first \$v] [case _::null 0] [else [\$sum [?for [in \$x \$v] [yield [\$leaves \$x]]]]]]]
  [else 1]]]
([\$count [?for [in \$i [\$range 1 100]] [yield [\$lit [[1], [2]]]]]],
 [\$count [?for [in \$i [\$range 1 100]] [yield [\$leaves [[1], [2]]]]]],
 [\$lit [[1, 2], [3], [], [4, 5, 6]]],
 [\$lit [[[1], [2]], [[3]], [[]], [[4, 5, 6]]]],
 [\$lit [[], []]],
 [\$leaves [[1, 2], [3], [], [4, 5, 6]]])'

const reentry_want = "(100, 100, '[[1, 2], [3], [], [4, 5, 6]]', '[[[1], [2]], [[3]], [[]], [[4, 5, 6]]]', '[[], []]', 6)"

fn reentry_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(reentry_program)}')
}

fn test_a_nested_native_call_keeps_the_outer_calls_cached_conversion() {
	walker := reentry_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	assert walker.output.trim_space() == reentry_want, walker.output
	compiled := reentry_run('CX_NATIVE=0')
	assert compiled.exit_code == 0, compiled.output
	assert compiled.output.trim_space() == reentry_want, 'compiled ${compiled.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nfcr_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := reentry_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	// the comprehension ran native, and a nested call found the entry held
	assert lines.any(it.starts_with('cx-native: ') && (it.ends_with('.dylib') || it.ends_with('.so') || it.ends_with('.tcc in memory'))), native.output
	assert lines.any(it.contains('free cache held by a running call')), native.output
	assert lines.filter(!it.starts_with('cx-')).join('\n') == reentry_want, 'native ${native.output}'
}
