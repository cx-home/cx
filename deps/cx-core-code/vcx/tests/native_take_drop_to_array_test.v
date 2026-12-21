module main

import os
import testenv

// native_take_drop_to_array_test.v — [?drop N S], [?take N S] over a native
// collection and [?to-array E] / [?to-sequence E] of a native collection run as
// native code (cx-private#2046: n-body's offset builds
// [?to-array ({…}, [?splice [?drop 1 $bodies]])]; each was "a node the native
// subset has no arm for", host site 0). Built with `cx build --native`, the
// executable runs under CX_NATIVE_STRICT=list: no def leaves native code, and the
// answers equal CX_NATIVE=0's (a drop or take answers a sequence, past the end
// an empty one).

const td_program = '[?def rest (\$xs) [?drop 1 \$xs]]
[?def head2 (\$xs) [?take 2 \$xs]]
[?def arr (\$xs) [?to-array \$xs]]
[?def lit (\$n) [?to-array (\$n, [+ \$n 1])]]
[?def recs (\$bs) [?to-array ({x: 0.0e0, m: 1.0e0}, [?splice [?drop 1 \$bs]])]]
[?def over (\$xs) [?drop 5 \$xs]]
[?def seqof (\$xs) [?to-sequence \$xs]]
{r: [\$rest [1, 2, 3]], h: [\$head2 [1, 2, 3]], a: [\$arr (4, 5)], l: [\$lit 7], b: [\$recs [{x: 1.0e0, m: 2.0e0}, {x: 3.0e0, m: 4.0e0}]], o: [\$over [1, 2]], s: [\$seqof (8, 9)]}
'

fn td_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_take_drop_and_to_array_run_natively_in_a_built_program() {
	if !td_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_ntd_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'td.cx')
	out := os.join_path(dir, 'td')
	os.write_file(prog, td_program) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	fell := run.output.split_into_lines().filter(it.starts_with('cx-native: fell back'))
	assert fell.len == 0, 'a take / drop / to-array left native code: ${fell}'
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.output.trim_space(), run.output
	assert run.output.contains('r: (2, 3)'), run.output
	assert run.output.contains('o: ()'), run.output
	assert run.output.contains('b: [{x: 0.0e0, m: 1.0e0}, {x: 3.0e0, m: 4.0e0}]'), run.output
}
