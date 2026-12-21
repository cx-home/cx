module main

import os
import testenv

// native_join_open_test.v — a join of slices tests its pieces' ranges once
// and copies a short piece by a word loop
// (https://github.com/cx-home/cx-private/issues/2120 S2). fannkuch-redux's
// rotate is three subarrays of a few words each: three memcpy calls and
// three range tests for every node of the permutation tree. With the lever
// (CX_NATIVE_JOIN_OPEN, on unless =0) the join carries one range test for
// the lot (its mark) and each piece under 32 items is a word loop; a piece
// of 32 or more is still memcpy. Answers: the walker's for a rotation of 12
// items and of 1,000 (the memcpy side), and with the switch off, which
// generates the per-piece tests and no mark.

const njo_program = "[?lib 'cx-stdlib/array' as=array]
[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def run (\$n \$len \$d)
  [?let [= \$p [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$r [\$rotate \$p \$len \$d]]
    ([\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i [\$array:get \$r \$i]]]]], [\$array:get \$r 1], [\$array:get \$r \$n])]]
[?for [in \$c ((12, 12, 1), (12, 7, 3), (1000, 1000, 1), (1000, 600, 500), (1000, 40, 2))] [yield [\$run [\$nth \$c 1] [\$nth \$c 2] [\$nth \$c 3]]]]
"

fn njo_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_a_join_of_short_slices_copies_by_words_with_one_range_test() {
	dir := os.join_path(os.temp_dir(), 'cx_njo_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'jo.cx')
	os.write_file(file, njo_program) or { panic(err) }
	walker := njo_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['1', '0'] {
		home := os.join_path(dir, 'h${arm}')
		os.mkdir_all(home) or { panic(err) }
		native := njo_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 CX_NATIVE_JOIN_OPEN=${arm}',
			file)
		assert native.exit_code == 0, native.output
		lines := native.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively (switch ${arm}): ${native.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native (switch ${arm}) ${native.output} vs walker ${walker.output}'
		cdir := os.join_path(home, '.cache', 'cx-native')
		mut src := ''
		for f in os.ls(cdir) or { []string{} } {
			if f.ends_with('.c') {
				src += os.read_file(os.join_path(cdir, f)) or { '' }
			}
		}
		assert src.contains('/* cxn join-slices */'), 'no generated join (switch ${arm})'
		marks := src.count('/* cxn join-open */')
		words := src.count('< 32) { for (k_ = 0;')
		if arm == '1' {
			assert marks >= 1, 'the join tests its pieces one by one (no join-open mark)'
			// rotate's three pieces are each a word loop below 32 items
			assert words >= 3, 'rotate\'s pieces copy by memcpy only (${words} word loops)'
		} else {
			assert marks == 0 && words == 0, 'the switch off still opens the join (${marks} marks, ${words} word loops)'
		}
	}
}
