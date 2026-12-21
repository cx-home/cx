module main

import os
import testenv

// native_par_map_for_arg_test.v — a [?map … [using [?fn …]] [par]] passed to a
// def that reads that parameter only as the source of its [?for]s runs as native
// code: the argument is the map's items as an array, which those loops read as
// they read the walker's eager iterator (cx-private#2046: fannkuch-redux's main
// hands its [par] tallies to combine, "a node the native subset has no arm
// for", host site 0). A def that reads the parameter any other way still gets
// the walker's iterator ([$kind-of] answers :iterator). Built with
// `cx build --native`, the first program runs under CX_NATIVE_STRICT=list with no
// def leaving native code; both answer as CX_NATIVE=0 does.

const pa_program = "[?def combine (\$ts) {s: [\$sum [?for [in \$t \$ts] [yield \$t.a]]], m: [\$max [?for [in \$t \$ts] [yield \$t.b]]]}]
[?def main (\$n) [?let [= \$t [\$combine [?map [\$range 1 \$n] [using [?fn (\$b) {a: \$b, b: [* \$b 2]}]] [par]]]] [?str '{\$t.s} {\$t.m}']]]
[\$main 4]
"

const pa_kind_program = "[?def kind (\$ts) [\$kind-of \$ts]]
[?def keep (\$n) [\$kind [?map [\$range 1 \$n] [using [?fn (\$b) [* \$b 3]]] [par]]]]
[\$keep 3]
"

fn pa_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn pa_build(name string, src string) (string, string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_npa_${name}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	return dir, out, off.output
}

fn test_a_par_map_read_only_by_the_callee_s_fors_runs_natively() {
	if !pa_kit() {
		return
	}
	dir, out, off := pa_build('pa', pa_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert off.contains("'10 8'"), off
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	// the program's own output carries no newline, so a fall line can follow it on its line
	fell := run.output.split_into_lines().filter(it.contains('cx-native: fell back'))
	assert fell.len == 0, 'a [par] map handed to a for-reading def left native code: ${fell}'
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.trim_space(), run.output
}

fn test_a_callee_that_asks_the_kind_still_gets_the_iterator() {
	if !pa_kit() {
		return
	}
	dir, out, off := pa_build('pk', pa_kind_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert off.contains(':iterator'), off
	run := os.execute(os.quoted_path(out))
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.trim_space(), run.output
}
