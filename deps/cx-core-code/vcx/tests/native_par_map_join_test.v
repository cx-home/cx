module main

import os
import testenv

// native_par_map_join_test.v — a [?let]-bound [?map … [using [?fn …]] [par]]
// whose name is read only as the parts of a join runs as native code: the items
// are bound as an array, which joins to the same text the walker's eager
// iterator does (cx-private#2046: regex-redux's main binds its [par] counts and
// joins them, "a node the native subset has no arm for", host site 2), through
// cx-stdlib/strings' join or the str-join builtin itself. Built
// with `cx build --native`, the executable runs under CX_NATIVE_STRICT=list: no
// def leaves native code, and the answers equal CX_NATIVE=0's.

const pj_program = "[?lib 'cx-stdlib/strings' as=str]
[?def main (\$xs) [?let [= \$c [?map \$xs [using [?fn (\$v) [?str '{\$v}!']]] [par]]]
                       [?str '{[\$str:join \$c \"-\"]}|{[\$str:length [\$str:join \$c \"\"]]}']]]
[?def raw (\$xs) [?let [= \$c [?map \$xs [using [?fn (\$v) [?str '<{\$v}>']]] [par]]] [\$str-join \$c ',']]]
{m: [\$main ('a', 'bb', 'c')], r: [\$raw ('x', 'y')]}
"

fn pj_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_a_let_bound_par_map_read_only_by_a_join_runs_natively() {
	if !pj_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_npj_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'pj.cx')
	out := os.join_path(dir, 'pj')
	os.write_file(prog, pj_program) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains('a!-bb!-c!|7'), off.output
	assert off.output.contains('<x>,<y>'), off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	// the program's own output carries no newline, so a fall line can follow it on its line
	fell := run.output.split_into_lines().filter(it.contains('cx-native: fell back'))
	assert fell.len == 0, 'a joined [par] map left native code: ${fell}'
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.output.trim_space(), run.output
}
