module main

import os
import testenv

// native_err_held_test.v — cx-private#2047: an effect call's err is an item
// where the walker holds it — a [?for]'s yield, an item of a `(…)` literal, a
// value of a record literal — and the walker goes on with it there:
// [$count [?for [in $i [$range 1 2]] [yield [$io:open "/nonexist/z" "r"]]]]
// is 2. Native code ended the run with that err as its answer (the design §1,
// errors case (ii), right only where the err is the run's answer): the
// executable `cx build --native` wrote exited 1 with CXER3401. A natively
// built program answers what the walker answers or is refused at build,
// never differs at run: each held case built plain `--native` answers the
// walker's answer, and built `--native --native-only` it is refused at build
// or answers it. The err where it IS the run's answer stays native.

fn neh_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const neh_head = "[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/csv' as=csv]
"

struct NehRun {
	code int
	out  string
}

fn neh_run(cmd string) NehRun {
	r := os.execute("perl -e 'alarm 600; exec @ARGV' ${cmd}")
	return NehRun{
		code: r.exit_code
		out:  r.output.trim_space()
	}
}

// neh_dir: a fresh directory for case NAME; @ in a body is it (no file named
// `none` is ever made there)
fn neh_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx-neh-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// neh_held: BODY answers WANT (exit 0) on the walker and under CX_NATIVE=0;
// built plain --native the executable answers WANT too; built --native-only
// the build is refused, or the executable answers WANT under
// CX_NATIVE_STRICT=top with no fallback
fn neh_held(name string, body string, want string) {
	cx := testenv.cx_bin()
	dir := neh_dir(name)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, neh_head + body.replace('@', dir)) or { panic(err) }
	q := os.quoted_path(cx)
	qp := os.quoted_path(prog)
	walker := neh_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${q} --allow-all ${qp}')
	assert walker.code == 0, '${name} walker: ${walker.out}'
	assert walker.out == want, '${name} walker ${walker.out}'
	interp := neh_run('env CX_NATIVE=0 ${q} --allow-all ${qp}')
	assert interp.code == 0, '${name} CX_NATIVE=0: ${interp.out}'
	assert interp.out == want, '${name} CX_NATIVE=0 ${interp.out}'
	if !neh_kit() {
		return
	}
	hd := 'env HOME=${os.quoted_path(dir)}'
	plain := os.join_path(dir, '${name}-n')
	b := neh_run('${hd} ${q} build --native --allow-all ${qp} -o ${os.quoted_path(plain)}')
	assert b.code == 0, '${name} --native build: ${b.out}'
	run := neh_run('${hd} ${os.quoted_path(plain)}')
	assert run.code == 0 && run.out == want, '${name} built --native: exit ${run.code} ${run.out} vs walker ${want}'
	strict := os.join_path(dir, '${name}-s')
	bs := neh_run('${hd} ${q} build --native --native-only --allow-all ${qp} -o ${os.quoted_path(strict)} 2>&1')
	if bs.code != 0 {
		// refused at build: the fallback is named
		assert bs.out.contains('fell back'), '${name} --native-only build failed without naming a fallback: ${bs.out}'
		return
	}
	errf := os.join_path(dir, 'strict.err')
	rs := neh_run('${hd} CX_NATIVE_STRICT=top ${os.quoted_path(strict)} 2>${os.quoted_path(errf)}')
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), '${name} strict=top fell back: ${list}'
	assert rs.code == 0 && rs.out == want, '${name} built --native-only: exit ${rs.code} ${rs.out} vs walker ${want}'
}

// the reported case: each yield an err the open answers, two items
fn test_an_effect_err_yielded_is_an_item() {
	neh_held('yield', '[\$count [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]',
		'2')
}

// the err reached through a [?let] inside the yield: the let answers it, and
// the yield holds it
fn test_an_effect_err_through_a_let_in_a_yield_is_an_item() {
	neh_held('letyield', '[\$count [?for [in \$i [\$range 1 2]] [yield [?let [= \$f [\$io:open "@/none" "r"]] \$f]]]]',
		'2')
}

// an impure def inlined into the yield: its open's err is the item
fn test_an_impure_defs_err_yielded_is_an_item() {
	neh_held('defyield', '[?def op impure (\$p) [\$io:open \$p "r"]]
[\$count [?for [in \$i [\$range 1 2]] [yield [\$op "@/none"]]]]',
		'2')
}

// the same comprehension in an impure def's own unit, not the top-level form
fn test_an_effect_err_yielded_in_a_def_is_an_item() {
	neh_held('inder', '[?def f impure () [\$count [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]]
[\$f]',
		'2')
}

// an item of a `(…)` literal
fn test_an_effect_err_in_a_sequence_literal_is_an_item() {
	neh_held('seqlit', '[\$count ([\$io:open "@/none" "r"], 1)]', '2')
}

// a value of a record literal: the record is built, its other member read
fn test_an_effect_err_in_a_record_literal_is_a_member() {
	neh_held('reclit', '[?let [= \$m {a: [\$io:open "@/none" "r"], b: 7}] \$m.b]', '7')
}

// where the err IS the run's answer (a [?let] binding, then a call over it),
// the built executable ends with the walker's err: its exit code and CXER code
fn test_an_effect_err_that_is_the_answer_stays_the_answer() {
	cx := testenv.cx_bin()
	name := 'answer'
	dir := neh_dir(name)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, neh_head +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$f [\$io:open [\$nth [\$env:argv] 2] "r"]] [\$count [?to-array [\$csv:rows \$f]]]]') or {
		panic(err)
	}
	// the training run reads a file that is there; the runs below one that is not
	good := os.join_path(dir, 'g.csv')
	os.write_file(good, 'k\n1\n') or { panic(err) }
	none_ := os.quoted_path(os.join_path(dir, 'none'))
	q := os.quoted_path(cx)
	walker := neh_run('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${q} --allow-all ${os.quoted_path(prog)} ${none_} 2>&1')
	assert walker.code == 1, '${name} walker: exit ${walker.code} ${walker.out}'
	assert walker.out.contains('CXER3401'), '${name} walker ${walker.out}'
	if !neh_kit() {
		return
	}
	hd := 'env HOME=${os.quoted_path(dir)}'
	plain := os.join_path(dir, '${name}-n')
	b := neh_run('${hd} ${q} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(plain)} -- ${os.quoted_path(good)}')
	assert b.code == 0, '${name} --native build: ${b.out}'
	run := neh_run('${hd} ${os.quoted_path(plain)} ${none_} 2>&1')
	assert run.code == walker.code, '${name} built --native: exit ${run.code} ${run.out} vs walker exit ${walker.code}'
	assert run.out.contains('CXER3401'), '${name} built --native: ${run.out}'
}

// neh_native: as neh_held, and the unit stays native — built
// `--native --native-only` the build is not refused, and the executable
// answers WANT under CX_NATIVE_STRICT=top with no fallback (cx-core-code#304:
// the err is kept as the item, no unit leaves native code for it)
fn neh_native(name string, body string, want string) {
	neh_held(name, body, want)
	if !neh_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := neh_dir(name + '-only')
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, neh_head + body.replace('@', dir)) or { panic(err) }
	q := os.quoted_path(cx)
	hd := 'env HOME=${os.quoted_path(dir)}'
	strict := os.join_path(dir, '${name}-s')
	bs := neh_run('${hd} ${q} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(strict)} 2>&1')
	assert bs.code == 0, '${name} --native-only build refused: ${bs.out}'
	errf := os.join_path(dir, 'strict.err')
	rs := neh_run('${hd} CX_NATIVE_STRICT=top ${os.quoted_path(strict)} 2>${os.quoted_path(errf)}')
	list := os.read_file(errf) or { '' }
	assert !list.contains('fell back'), '${name} strict=top fell back: ${list}'
	assert rs.code == 0 && rs.out == want, '${name} built --native-only: exit ${rs.code} ${rs.out} vs walker ${want}'
}

// cx-core-code#304: the issue's own example stays native — the open's err is
// kept as the yielded item (the walker's 2), the unit is not refused
fn test_the_issue_example_stays_native() {
	neh_native('native', '[\$count [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]',
		'2')
}

// an impure def's err yielded stays native too
fn test_an_impure_defs_err_yielded_stays_native() {
	neh_native('defnative', '[?def op impure (\$p) [\$io:open \$p "r"]]
[\$count [?for [in \$i [\$range 1 2]] [yield [\$op "@/none"]]]]',
		'2')
}

// cx-core-code#304, the second case: a host site that is no effect call — a
// cast of a text that is no int — inside a held place, after the run acted
// (the write): the walker holds the cast's err as the item and goes on
fn test_a_cast_err_yielded_after_an_effect_is_an_item() {
	neh_held('castyield', '[?let [= \$w [\$io:write-file "@/o.txt" "a"]] [\$count [?for [in \$i [\$range 1 2]] [yield [cast [?str "x{\$i}"] :int]]]]]',
		'2')
}

// the same cast's err as a value of a record literal, its other member read
fn test_a_cast_err_in_a_record_after_an_effect_is_a_member() {
	neh_held('castrec', '[?let [= \$w [\$io:write-file "@/o.txt" "a"]] [= \$m {a: [cast [?str "x{\$w}"] :int], b: 7}] \$m.b]',
		'7')
}

// a path on an err row (an item the opens answered, held), after the run
// acted: the walker's step of an err is the err, held as the item
fn test_a_path_on_an_err_row_is_an_item() {
	neh_held('pathrow', '[?let [= \$rows [?to-array [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]] [\$count [?for [in \$r \$rows] [yield \$r.name]]]]',
		'2')
}

// a call over that step: the walker's call over an err answers the err, held
fn test_a_call_over_a_path_on_an_err_row_is_an_item() {
	neh_held('pathcall', '[?let [= \$rows [?to-array [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]] [\$count [?for [in \$r \$rows] [yield [\$string \$r.name]]]]]',
		'2')
}

// https://github.com/cx-home/cx-core-code/issues/305: an effect whose answer
// has a scalar shape (a text), the read of a file that is not there, after the
// run acted — the walker holds the err as the item (2). Native code keeps the
// item in its scalar shape and the err beside it (the comprehension's side err
// list), [$count] ignores it: built --native-only it answers 2 with no fallback
fn test_a_scalar_effects_err_yielded_is_an_item() {
	neh_native('readyield', '[?let [= \$w [\$io:write-file "@/o.txt" "a"]] [\$count [?for [in \$i [\$range 1 2]] [yield [\$io:read-file [?str "@/none{\$i}"]]]]]]',
		'2')
}

// cx-core-code#305: the same read, a file that is there and one that is not —
// the walker's text and err are both items
fn test_a_scalar_effects_text_and_err_is_an_item() {
	neh_native('readmix', '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] [\$count [?for [in \$i [\$range 1 2]] [yield [\$io:read-file [?str "@/o{\$i}.txt"]]]]]]',
		'2')
}

const neh_rd = '[?def rd impure (\$p) [\$str-length [\$io:read-file \$p]]]
'

// cx-core-code#305: a fold over held scalar effect answers with no err stays
// native (the shape the side err list leaves scalar): [$sum] of two lengths
fn test_a_sum_over_held_scalar_effects_stays_native() {
	neh_native('sumok', neh_rd + '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] [= \$x [\$io:write-file "@/o2.txt" "bc"]] [\$sum [?for [in \$i [\$range 1 2]] [yield [\$rd [?str "@/o{\$i}.txt"]]]]]]',
		'3')
}

// a string builtin over the held step of an err: the walker's call over an
// err is the err, held as the item
fn test_a_builtin_over_a_path_on_an_err_row_is_an_item() {
	neh_held('pathlen', '[?let [= \$rows [?to-array [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]] [\$count [?for [in \$r \$rows] [yield [\$str-length \$r.name]]]]]',
		'2')
}

// cx-core-code#305 piece 1b: [$count] over an impure def's held text answers,
// one an err — the def's answer is the read itself, so the def inlined into
// the caller's unit carries the held place to its tail call (the walker holds
// the def's answer, which is its tail's): 2, native, no fallback
const neh_rdt = '[?def rdt impure (\$p) [\$io:read-file \$p]]\n'

fn test_a_count_over_held_def_answers_with_an_err() {
	neh_native('countdef', neh_rdt + '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] [\$count [?for [in \$i [\$range 1 2]] [yield [\$rdt [?str "@/o{\$i}.txt"]]]]]]',
		'2')
}

// piece 1b: the def's answer is the tail of a [?let] in its body
const neh_rdl = '[?def rdl impure (\$p) [?let [= \$q [?str "{\$p}"]] [\$io:read-file \$q]]]\n'

fn test_a_count_over_held_def_let_tail_answers_with_an_err() {
	neh_native('countlet', neh_rdl + '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] [\$count [?for [in \$i [\$range 1 2]] [yield [\$rdl [?str "@/o{\$i}.txt"]]]]]]',
		'2')
}

// cx-core-code#305 piece 2: the item consumers over the kept items read the
// side err list as the walker reads its items. Each program holds the
// consumer's answer as an item of a `(…)` literal ([$count (…)]), so its
// training run exits 0 and an err answer is held, not the run's
const neh_it = '[?for [in \$i [\$range 1 3]] [yield [\$io:read-file [?str "@/o{\$i}.txt"]]]]'
const neh_w1 = '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] [= \$x [\$io:write-file "@/o3.txt" "c"]] '

// [$first]: item 1 is a text, items 2 an err — the walker's first is the text
fn test_first_over_kept_items_is_the_text() {
	neh_native('kfirst', neh_w1 + '[\$str-length [\$first ' + neh_it + ']]]', '1')
}

// [$nth … 2]: the err item, held — the walker's count of the literal is 2
fn test_nth_of_a_kept_err_item_is_held() {
	neh_native('knth', neh_w1 + '[\$count ([\$nth ' + neh_it + ' 2], 1)]]', '2')
}

// [$nth … 3] and [$last]: texts, read as texts
fn test_nth_and_last_of_kept_text_items() {
	neh_native('knth3', neh_w1 + '[+ [\$str-length [\$nth ' + neh_it + ' 3]] [\$str-length [\$last ' + neh_it + ']]]]', '2')
}

// [$str-join] over items one of which is an err: the walker's join is the
// err, held
fn test_str_join_over_kept_items_is_the_err_held() {
	neh_native('kjoin', neh_w1 + '[\$count ([\$str-join ' + neh_it + ' ","], 1)]]', '2')
}

// [$sum] held over kept sizes (io:size answers an int), one an err: the walker's sum is the err, held
fn test_sum_held_over_kept_items_is_the_err_held() {
	neh_native('ksum', neh_w1 + '[\$count ([\$sum [?for [in \$i [\$range 1 3]] [yield [\$io:size [?str "@/o{\$i}.txt"]]]]], 1)]]', '2')
}

// cx-core-code#305 piece 2b: [?reduce] over kept items — the walker's reduce
// answers the first err item whatever its lambda does, held here: 2
fn test_reduce_held_over_kept_items_is_the_err_held() {
	neh_native('kred', neh_w1 + '[\$count ([?reduce [?for [in \$i [\$range 1 3]] [yield [\$io:size [?str "@/o{\$i}.txt"]]]] [using [?fn (\$a \$x) [+ \$a \$x]]] [init 0]], 1)]]', '2')
}

// piece 2b: the same reduce with every item a size folds natively: 3
fn test_reduce_over_kept_items_with_no_err_folds() {
	neh_native('kredok', '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] [= \$x [\$io:write-file "@/o2.txt" "b"]] [= \$y [\$io:write-file "@/o3.txt" "c"]] [?reduce [?for [in \$i [\$range 1 3]] [yield [\$io:size [?str "@/o{\$i}.txt"]]]] [using [?fn (\$a \$x) [+ \$a \$x]]] [init 0]]]', '3')
}

// cx-core-code#305 piece 3 (the issue's last paragraph): an err nested below
// the held value — the walker's call of an err is the err (ERR-PROP-1), so the
// yield is the err and the count goes on. pw1 writes o1.txt only; o2.txt is
// not there
const neh_pw1 = '[?let [= \$w [\$io:write-file "@/o1.txt" "a"]] '

// the read's err under [+ 1 [$str-length …]]: 2
fn test_an_effect_err_nested_below_the_yield_is_an_item() {
	neh_held('pnest', neh_pw1 + '[\$count [?for [in \$i [\$range 1 2]] [yield [+ 1 [\$str-length [\$io:read-file [?str "@/o{\$i}.txt"]]]]]]]]',
		'2')
}

// a path on an err row under [+ 1 [$str-length …]]: 2
fn test_a_path_err_nested_below_the_yield_is_an_item() {
	neh_held('ppath', '[?let [= \$rows [?to-array [?for [in \$i [\$range 1 2]] [yield [\$io:open "@/none" "r"]]]]] [\$count [?for [in \$r \$rows] [yield [+ 1 [\$str-length \$r.name]]]]]]',
		'2')
}

// an inlined pure def called over the read that may be an err: 2
fn test_a_pure_def_over_an_effect_err_is_an_item() {
	neh_held('ppdef', '[?def ln (\$s) [\$str-length \$s]]\n' + neh_pw1 + '[\$count [?for [in \$i [\$range 1 2]] [yield [\$ln [\$io:read-file [?str "@/o{\$i}.txt"]]]]]]]',
		'2')
}

// a held [$sum] over yields with the err nested below: the sum is the err, one item
fn test_a_held_sum_over_a_nested_err_is_the_err() {
	neh_held('psum', neh_pw1 + '[\$count ([\$sum [?for [in \$i [\$range 1 2]] [yield [+ 1 [\$str-length [\$io:read-file [?str "@/o{\$i}.txt"]]]]]]])]]',
		'1')
}
