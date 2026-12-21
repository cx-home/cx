module main

import os
import testenv

// native_par_def_loop_test.v — a [par] map whose body CALLS a def that loops
// (or recurses) runs on the native parallel loop's workers in an executable
// built `cx build --native --native-only`, from two items, as the walker's
// par_map runs any [par] map of two or more (https://github.com/cx-home/cx-private/issues/2052).
// gen_map_loop_or_par took a body as 'worth a thread' only when the loop sat
// in the body's own nodes (cn_has_loop walks the call's arguments, not the
// inlined callee) or the body called a def the evaluator answers; a pure def
// inlined as native code that loops was neither, so the map was refused as a
// [par] loop and the bare map ran as the SERIAL native loop: binary-trees'
// depth lines (8 items at N=21), mandelbrot's rows and fannkuch-redux's
// rotations all ran on one thread in their executables (box-2, the train 209
// OUTs: binary-trees d=18 user 0.76 s / real 0.76 s against the walker's
// 16.7 s / 4.1 s; mandelbrot 0.90 / 0.92; fannkuch-redux 0.40 / 0.42), while
// the game's Go entries use every core. Each case is one program's shape: the
// executable answers the walker's answer under CX_NATIVE_STRICT=list, and
// its trace names the native [par] loop.

fn npd_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn npd_check(name string, src string) {
	cx := testenv.cx_bin()
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	if !npd_kit() {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-npd-${name}-${os.getpid()}')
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
	run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=list CX_NATIVE_TRACE=1 ${os.quoted_path(out)}")
	assert run.exit_code == 0, '${name} strict run: ${run.output}'
	assert !run.output.contains('fell back'), '${name} strict run fell back: ${run.output}'
	lines := run.output.split_into_lines()
	got := lines.filter(!it.starts_with('cx-')).join('\n')
	assert got == walker.output.trim_space(), '${name} native ${got} vs walker ${walker.output.trim_space()}'
	assert lines.filter(it.starts_with('cx-native: native [par] loop, ')).len > 0, '${name}: the [par] map ran as the serial native loop (no native [par] loop line): ${run.output}'
}

// binary-trees.cx:35 — a partial's [par] map spliced into a list; the partial
// is a def whose body is a comprehension over a recursive def's answers
fn test_a_spliced_par_map_of_a_looping_def_runs_on_workers() {
	npd_check('bt', '[?def tree (\$d) [?if [= \$d 0] [then []] [else [?let [= \$e [- \$d 1]] [[\$tree \$e], [\$tree \$e]]]]]]
[?def check (\$t) [?match \$t [case [\$l, \$r] [+ 1 [\$check \$l] [\$check \$r]]] [else 1]]]
[?def line (\$k \$d) [?let [= \$c [\$sum [?for [in \$_ [\$range 1 [* 4 \$d]]] [yield [\$check [\$tree \$d]]]]]] [?str "{\$d} {[* \$k \$c]}"]]]
[?def main (\$n) ("a", [?splice [?map [\$range 4 \$n 2] [using [\$line \$n _]] [par]]], "b")]
[\$main 10]')
}

// fannkuch-redux.cx:44 — a lambda's [par] map handed to a def that folds it;
// the lambda calls a def that loops
fn test_a_handed_par_map_of_a_lambda_calling_a_looping_def_runs_on_workers() {
	npd_check('fk', '[?def tally (\$b \$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break {sum: \$s, most: [+ \$b \$i]}]] [else [continue [+ \$i 1] [+ \$s [* \$b \$i]]]]]]]
[?def combine (\$ts) [?reduce \$ts [using [?fn (\$a \$t) {sum: [+ \$a.sum \$t.sum], most: [?if [> \$t.most \$a.most] [then \$t.most] [else \$a.most]]}]] [init {sum: 0, most: 0}]]]
[?def main (\$n) [?let [= \$t [\$combine [?map [\$range 0 [- \$n 1]] [using [?fn (\$b) [\$tally \$b 1000]]] [par]]]] [?str "{\$t.sum} {\$t.most}"]]]
[\$main 9]')
}
