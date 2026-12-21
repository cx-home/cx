module main

import os
import testenv

// native_par_map_value_test.v — family C (cx-private#2046): a [par] map whose
// value is used as it is — not under [?to-array] — runs in native code. The
// four programs of the --native-only list that stop at the [par] map's host
// site ('host site N: iter_ map_par', cx-private#2046 issuecomment-6953221224)
// use it so: binary-trees and mandelbrot splice a partial's map into a list,
// fannkuch-redux hands a lambda's map to a def, regex-redux binds a lambda's
// map in a [?let]. Each case below is one of those shapes at the programs'
// sizes (a handful of items, under the native [par] loop's bound): built with
// `cx build --native --native-only` it writes an executable (no 'fell back'
// line under the strict rule), the executable answers the walker's answer
// under CX_NATIVE_STRICT=1, and the program answers the same under
// CX_NATIVE=0. Red on 19bd2413 (fam-c7's tree for the strict names): every
// case is refused at '(host site 0: iter_ map_par)'.

fn npv_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// npv_check builds src --native-only, runs the executable strict, and holds
// its answer to the walker's (CX_NATIVE=0, compiled defs off) and to the
// interpreted run's (CX_NATIVE=0 alone)
fn npv_check(name string, src string) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output.trim_space() == walker.output.trim_space(), '${name} CX_NATIVE=0 ${interp.output} vs walker ${walker.output}'
	if !npv_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-npv-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list ${os.quoted_path(out)}")
	assert run.exit_code == 0, '${name} strict run: ${run.output}'
	assert !run.output.contains('fell back'), '${name} strict run fell back: ${run.output}'
	assert run.output.trim_space() == walker.output.trim_space(), '${name} native ${run.output} vs walker ${walker.output}'
}

// binary-trees.cx:35 / mandelbrot.cx:36 — a partial's [par] map spliced into a list
fn test_a_partials_par_map_spliced_into_a_list_runs_native() {
	npv_check('splice', '[?def line (\$k \$d) [?str "{\$d} {[* \$k \$d]}"]]
[?def main (\$n) ("a", [?splice [?map [\$range 4 \$n 2] [using [\$line \$n _]] [par]]], "b")]
[\$main 12]')
}

// fannkuch-redux.cx:44 — a lambda's [par] map handed to a def that folds it
fn test_a_lambdas_par_map_handed_to_a_def_runs_native() {
	npv_check('handed', '[?def tally (\$b) {sum: [* \$b \$b], most: \$b}]
[?def combine (\$ts) [?reduce \$ts [using [?fn (\$a \$t) {sum: [+ \$a.sum \$t.sum], most: [?if [> \$t.most \$a.most] [then \$t.most] [else \$a.most]]}]] [init {sum: 0, most: 0}]]]
[?def main (\$n) [?let [= \$t [\$combine [?map [\$range 0 [- \$n 1]] [using [?fn (\$b) [\$tally \$b]]] [par]]]] [?str "{\$t.sum} {\$t.most}"]]]
[\$main 9]')
}

// regex-redux.cx:20 — a lambda's [par] map answering strings, bound in a [?let]
fn test_a_lambdas_par_map_bound_in_a_let_runs_native() {
	npv_check('bound', '[?def main (\$n) [?let [= \$c [?map [\$range 1 \$n] [using [?fn (\$v) [?str "{\$v} {[* \$v \$v]}"]]] [par]]] [?str "{[\$count \$c]} {[\$nth \$c 3]}"]]]
[\$main 9]')
}
