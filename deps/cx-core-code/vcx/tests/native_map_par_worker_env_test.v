module main

import os
import testenv

// native_map_par_worker_env_test.v — a [?map … [par]] pool worker runs every
// item it takes on one private env (its own root frame over the enclosing
// bindings, its own copy of the closures table, its own frame pool), the
// way the sequential form runs every item on the caller's env
// (cx-private#1934 lever 5; code.md §8.10.5: the closure is pure and the
// answer is in source order always). Before, the env was built per item,
// and with cx-stdlib/math + strings in scope the closures table's clone
// cost spectral-norm's row map ~30 µs an item. The program keeps more
// items than workers on every form ([par], [par 2], [par 3]), so each
// worker runs many items on its one env: a [?let] name bound by one item
// does not reach the next, an item that answers an err value rides at its
// own index and the items beside it answer, an empty source answers (),
// and a native def whose body hosts the map answers the walker's text.

const native_mpw_program = '[?lib \x27cx-stdlib/math\x27 as=math]
[?lib \x27cx-stdlib/strings\x27 as=str]
[?def times (\$u)
  [?to-array [?map [\$range 1 [\$count \$u]]
    [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [/ 1.0e0 [+ \$i \$j]] \$uj]]]]]]
    [par]]]]
[?def sq (\$x) [* \$x \$x]]
[?def rows (\$xs \$k) [?to-sequence [?map \$xs [using [?fn (\$i) [?let [= \$y [\$sq \$i]] [+ \$y [\$math:floor \$k]]]]] [par 2]]]]
[?def names (\$xs) [\$str:join [?map \$xs [using [?fn (\$i) [?let [= \$t [\$str:repeat \x27ab\x27 \$i]] [\$concat \$i \x27:\x27 \$t]]]] [par]] \x27,\x27]]
[?def halves (\$xs) [?to-sequence [?map \$xs [using [?fn (\$x) [/ 100 \$x]]] [par 3]]]]
[?let [= \$u [?for-array [in \$_ [\$range 1 300]] [yield 1.0e0]]]
  {t: [\$math:floor [* 1000 [\$sum [\$times [\$times \$u]]]]], r: [\$rows [\$range 1 50] 2.5e0], n: [\$names [\$range 1 9]], e: [\$halves (5, 0, 4, 0, 2)], z: [\$halves ()]}]'

fn mpw_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_mpw_program)}')
}

fn test_a_par_map_worker_runs_its_items_on_one_env() {
	walker := mpw_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	// the err members make the answer an error value (exit 1); the rows beside them answer
	assert walker.exit_code == 1, walker.output
	// source order always, a [?let] name bound afresh by every item
	assert walker.output.contains('r: (3, 6, 11, 18, 27, 38, 51, 66, 83, 102, 123, 146, 171, 198, 227, 258, 291, 326, 363, 402, 443, 486, 531, 578, 627, 678, 731, 786, 843, 902, 963, 1026, 1091, 1158, 1227, 1298, 1371, 1446, 1523, 1602, 1683, 1766, 1851, 1938, 2027, 2118, 2211, 2306, 2403, 2502)'), walker.output
	assert walker.output.contains("n: '1:ab,2:abab,3:ababab,4:abababab,5:ababababab,6:abababababab,7:ababababababab,8:abababababababab,9:ababababababababab'"), walker.output
	// an item's err value rides at its own index; the items beside it answer
	assert walker.output.contains("e: (20, [err code=cx-err:CXER0101 message='division by zero'"), walker.output
	assert walker.output.contains(', 25, [err code=cx-err:CXER0101'), walker.output
	assert walker.output.contains(', 50), z: ()'), walker.output
	assert walker.output.contains('t: 735478'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_mpw_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := mpw_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == walker.exit_code, native.output
	lines := native.output.split_into_lines()
	// times runs native and hosts its [par] map on the walker's pool
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
	assert !native.output.contains('cx-native: bail'), 'a native run bailed: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
