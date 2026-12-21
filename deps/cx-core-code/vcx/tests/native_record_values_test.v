module main

import os
import testenv

// native_record_values_test.v — cx-private#2047 (the cx pivots queries' row
// printer and checksum): a [?for] or a [?reduce] over [$map:values R], R a
// native record, runs in native code — the record's fields walked in its key
// order, each with its own shape (the [?for] by runs of one shape, as over a
// literal of mixed shapes; the [?reduce] one step per field). On merged head
// e81047d88 (core 56a0216) [$map:values R] was a call through the evaluator
// with an opaque answer, so the comprehension over it was a compiled-tree node
// ('to_seq array'): beside the row printer's env:write-line every query's
// top-level form was refused ('an effect call beside a compiled-tree node
// (to_seq array) that may leave the run (cx-private#2055)', then 'for_ over
// o'), and cb-ck's inner fold listed 'a node the native subset has no arm for
// ran on the compiled tree (… reduce over call_d cbmap:values)'. Built with
// `cx build --native --native-only` each program writes an executable and
// answers the walker's answer under CX_NATIVE_STRICT=top and =list.

fn nrv_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn nrv_check(name string, src string, want string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nrv-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, '${name} walker: ${walker.output}'
	assert walker.output.trim_space() == want, '${name} walker ${walker.output}'
	interp := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0: ${interp.output}'
	assert interp.output.trim_space() == want, '${name} CX_NATIVE=0 ${interp.output}'
	if !nrv_kit() {
		return
	}
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	assert !b.output.contains('fell back'), '${name} fell back: ${b.output}'
	assert b.exit_code == 0, '${name} --native-only build: ${b.output}'
	for mode in ['top', 'list'] {
		errf := os.join_path(dir, 'strict-${mode}.err')
		run := os.execute("perl -e 'alarm 120; exec @ARGV' env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=${mode} ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
		list := os.read_file(errf) or { '' }
		assert !list.contains('fell back'), '${name} strict=${mode} fell back: ${list}'
		assert run.exit_code == 0, '${name} strict=${mode}: ${run.output} ${list}'
		assert run.output.trim_space() == want, '${name} strict=${mode} native ${run.output} vs walker ${want}'
	}
}

// the pivots queries' row printer: each answer row's values joined by '|',
// a line written per row — a text, a float and an int field
fn test_row_printer_over_a_records_values_runs_native() {
	nrv_check('printer', "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/strings' as=str]
[?let [= \$n [\$count [\$env:argv]]]
      [= \$ans ({k: 'a', x: 1.5e0, c: \$n}, {k: 'b', x: 2.5e0, c: [+ \$n 1]})]
  [?do [\$env:write-line [\$string \$n]]
       [?to-array [?for [in \$a \$ans] [yield [\$env:write-line [\$str:join [?to-array [?for [in \$v [\$map:values \$a]] [yield [\$string \$v]]]] '|']]]]]
       [\$env:exit 0]]]",
		'1\na|1.5e0|1\nb|2.5e0|2')
}

// cb-ck's fold: the rows' cells summed as floats, the inner fold over a
// record's values of two shapes (the module under another alias, as the
// pivots queries import it)
fn test_fold_over_a_records_values_runs_native() {
	nrv_check('fold', "[?lib 'cx-stdlib/map' as=cbmap]
[?def ck (\$rows) [?reduce \$rows [using [?fn (\$a \$r) [+ \$a [?reduce [\$cbmap:values \$r] [using [?fn (\$b \$v) [+ \$b [cast \$v :float]]]] [init 0.0e0]]]]] [init 0.0e0]]]
[?def main (\$n) [\$ck ({x: 1.5e0, c: \$n}, {x: 2.5e0, c: [+ \$n 1]})]]
[\$main 4]",
		'1.3e1')
}

// the other spellings: the builtin map-values by its own name, a record of
// one field, a record of one shape (all floats), text, bool and int fields
// joined, and the fold's step reading the fields' order (a text
// built in key order)
fn test_record_values_spellings_run_native() {
	nrv_check('spell', "[?lib 'cx-stdlib/map' as=map]
[?lib 'cx-stdlib/strings' as=str]
[?def one (\$r) [?reduce [\$map-values \$r] [using [?fn (\$b \$v) [+ \$b \$v]]] [init 0]]]
[?def same (\$r) [\$str:join [?to-array [?for [in \$v [\$map:values \$r]] [yield [\$string \$v]]]] ',']]
[?def order (\$r) [?reduce [\$map:values \$r] [using [?fn (\$b \$v) [\$str:join (\$b, [\$string \$v]) '']]] [init '']]]
[?def nest (\$r) [\$str:join [?to-array [?for [in \$v [\$map:values \$r]] [yield [\$string \$v]]]] ';']]
[?def main (\$n) {one: [\$one {a: \$n}], same: [\$same {p: 1.5e0, q: 2.5e0}], order: [\$order {z: 'c', y: \$n, x: 'a'}], nest: [\$nest {s: 'x', b: true, n: \$n}]}]
[\$main 7]",
		"{one: 7, same: '1.5e0,2.5e0', order: c7a, nest: 'x;true;7'}")
}
