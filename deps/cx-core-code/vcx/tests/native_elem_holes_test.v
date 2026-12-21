module main

import os
import testenv

// native_elem_holes_test.v — an element literal with attributes whose values
// read the def's names (`[w26 side='cx' rows=$n held=$k]`, the answer of
// cx-platform-store#26's w26.cx run and gen defs) compiles: the walker
// builds it over the names bound from their slots (wlit_holes / exec_wlit;
// the native 'wlit' host binds the values handed in). Before, the literal
// was refused as a constant and the impure def had no compiled tree, so
// `cx build --native --native-only` fell back at it ('an impure def ran on
// the walker (no compiled tree)', cx-private#2047's class; box-1's read of
// 11-20). Here the OUT runs under CX_NATIVE_STRICT=list with no fallback
// line and the walker's answer.

const native_elem_holes_program = "[?lib 'cx-stdlib/time' as=t]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/env' as=env]
[?const per 10]
[?def doc-of (\$i) [row id=[\$string \$i] [customer [?str \"customer-{[% \$i 100000]}\"]]]]
[?def slice-of (\$from \$to) [?to-sequence [?for [in \$i [\$range \$from \$to]] [yield [\$doc-of \$i]]]]]
[?def gen impure (\$n)
  [?let [= \$t0 [\$t:monotonic-now]]
        [= \$k [?loop [= \$from 1] [= \$acc 0]
                [?if [> \$from \$n] [then [break \$acc]]
                  [else [?let [= \$to [\$min \$n [+ \$from [- \$per 1]]]]
                              [= \$ds [\$slice-of \$from \$to]]
                              [= \$as [?to-sequence [?for [in \$d \$ds] [yield [?str \"orders/{\$d@id}\"]]]]]
                          [continue [+ \$to 1] [+ \$acc [+ [\$count \$ds] [\$count \$as]]]]]]]]]
        [= \$ms [- [\$t:monotonic-now] \$t0]]
    [w26 side='cx-gen' rows=\$n held=[+ \$k [* 0 [\$min \$ms 0]]]]]]
[?let [= \$n [\$str:to-int [\$nth [?to-sequence [\$env:argv]] 2]]] [\$gen \$n]]
"

fn test_an_element_literal_with_holes_runs_native_in_out() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_neh_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'gen.cx')
	os.write_file(prog, native_elem_holes_program) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} 100')
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('rows=100') && walker.output.contains('held=200'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	out := os.join_path(dir, 'gen.n')
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 100')
	assert b.exit_code == 0, 'the OUT did not build: ${b.output}'
	assert !b.output.contains('fell back'), 'the training run fell back: ${b.output}'
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)} 100')
	assert run.exit_code == 0, 'the OUT left native code under =list: ${run.output}'
	assert !run.output.contains('fell back'), run.output
	assert run.output.trim_space() == walker.output.trim_space(), 'native ${run.output} vs walker ${walker.output}'
}

// An element literal in a comprehension's [yield] whose holes read the names
// the comprehension binds — $group (with a path: the walker's column read),
// $count, $key, a binder, a local [?fn] called in an attribute — answers as
// the walker answers. With wlit_holes alone the literal compiled as a .wlit
// whose slots no reader of the tree saw: [group-by] did not build $group
// (need_group read the yield's .local nodes only) and
// `[t s=[$sum $group/v]]` answered [t s=0] for the walker's [t s=3] — a
// wrong answer (merge 173's verify-playground-examples, example
// 126-group-aggregate: amt=0 for 150 / 280 / 300; the rider was dropped).
const elem_holes_group_programs = [
	'[?let [= \$d [r [o a=1] [o a=2]]] [?for [in \$o \$d/o] [= \$v \$o/@a] [group-by 1] [yield [t s=[\$sum \$group/v]]]]]',
	'[?let [= \$d [r [o g=x a=1] [o g=y a=2] [o g=x a=4]]] [?for [in \$o \$d/o] [= \$v \$o/@a] [group-by \$o/@g] [yield [t k=\$key n=\$count s=[\$sum \$group/v]]]]]',
	'[?let [= \$d [r [o g=x a=1] [o g=y a=2] [o g=x a=4]]] [?for [in \$o \$d/o] [= \$v \$o/@a] [group-by \$o/@g] [yield [t k=\$key n=\$count]]]]',
	'[?let [= \$d [r [o g=x a=1] [o g=y a=2] [o g=x a=4]]] [?for [in \$o \$d/o] [= \$v \$o/@a] [group-by \$o/@g] [yield [t n=[\$count \$group]]]]]',
	'[?let [= \$d [r [o a=1] [o a=2]]] [?for [in \$o \$d/o] [= \$v \$o/@a] [yield [t a=\$v b=[+ \$v 1] o=\$o/@a]]]]',
	'[?let [= \$f [?fn \$x [+ \$x 1]]] [= \$n 4] [t a=[\$f \$n] b=\$n]]',
	'[?def tot (\$d) [?for [in \$o \$d/o] [= \$v \$o/@a] [group-by 1] [yield [t s=[\$sum \$group/v] n=\$count]]]]\n[\$tot [r [o a=1] [o a=2]]]',
]

fn test_an_element_literal_reading_a_comprehensions_names_answers_as_the_walker() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nehg_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, src in elem_holes_group_programs {
		prog := os.join_path(dir, 'g${i}.cx')
		os.write_file(prog, src + '\n') or { panic(err) }
		walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		assert walker.exit_code == 0, 'program ${i}: ${walker.output}'
		compiled := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		assert compiled.exit_code == 0, 'program ${i}: ${compiled.output}'
		assert compiled.output == walker.output, 'program ${i}: compiled ${compiled.output} vs walker ${walker.output}'
		native := os.execute('env CX_NATIVE=sync ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		assert native.exit_code == 0, 'program ${i}: ${native.output}'
		assert native.output == walker.output, 'program ${i}: native ${native.output} vs walker ${walker.output}'
		if i == 0 {
			assert walker.output.contains('s=3'), walker.output
		}
	}
}

// An element literal whose holes read a name the def does not bind — a
// [?let]-bound name of the enclosing body read inside a [?fn] (the lambda's
// capture), a module [?const] — answers as the walker answers, compiled and
// under CX_NATIVE=sync. With wlit_holes reading the def's own slots only, a
// free name in a hole was left to eval_literal in the run's env, which holds
// no capture: merge 180's prep read 'unbound variable $BOARD' (a [?const]
// read in flows/dispatch-acts.cx's box tick) and 'unbound variable $root'
// (a let-bound name read by an element literal inside a ?fn called from
// another ?fn, F-lock70) under dispatch-flow-gate, and the elem-holes rider
// was dropped.
const elem_holes_free_programs = [
	"[?let [= \$root 'R1'] [= \$u [?fn (\$h5 \$ok) [usage root=\$root w=\$h5 ok=\$ok]]] [= \$one [?fn (\$label \$h5 \$ok) [?let [= \$s [\$u \$h5 \$ok]] [r l=\$label \$s]]]] [\$one 'a' '50' 'true']]",
	"[?let [= \$root 'R1'] [= \$u [?fn (\$h) [usage root=\$root w=\$h]]] [\$u '5']]",
	"[?const B 'board']\n[?let [= \$u [?fn (\$x) [usage b=\$B x=\$x]]] [= \$one [?fn (\$y) [?let [= \$s [\$u \$y]] [r \$s]]]] [\$one '1']]",
	"[?const B 'board']\n[?def mk (\$x) [usage b=\$B x=\$x n=[\$count \$B]]]\n[\$mk 1]",
	"[?const B 'board']\n[?def mk (\$x) [?let [= \$f [?fn (\$k) [usage b=[\$concat 'post on ' \$B] k=\$k x=\$x]]] [\$f 2]]]\n[\$mk 1]",
]

fn test_an_element_literal_reading_a_free_name_answers_as_the_walker() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nehf_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, src in elem_holes_free_programs {
		prog := os.join_path(dir, 'f${i}.cx')
		os.write_file(prog, src + '\n') or { panic(err) }
		walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		assert walker.exit_code == 0, 'program ${i}: ${walker.output}'
		assert !walker.output.contains('unbound'), 'program ${i}: ${walker.output}'
		compiled := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		assert compiled.exit_code == 0, 'program ${i}: ${compiled.output}'
		assert compiled.output == walker.output, 'program ${i}: compiled ${compiled.output} vs walker ${walker.output}'
		native := os.execute('env CX_NATIVE=sync ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		assert native.exit_code == 0, 'program ${i}: ${native.output}'
		assert native.output == walker.output, 'program ${i}: native ${native.output} vs walker ${walker.output}'
		if i == 0 {
			assert walker.output.contains('root=R1') || walker.output.contains("root='R1'"), walker.output
		}
	}
}

// An element literal whose hole reads a module [?const] by its BARE name
// (`[$count TB]`, `[$c:member $bx TB]` — a const is read without `$`, code.md
// §12.5) answers as the walker answers, compiled and under CX_NATIVE=sync.
// With wlit_holes keying the `$`-reads only, the bare name was left to
// eval_literal in the run's env, whose root scope is the caller's, not the
// def's module: the bare word read as its text ('TB', one item) — merge 181's
// pin read dispatch-flow-gate RED on F-slots (flows/dispatch-acts.cx
// box-overload-of: `[$c:member $bx TOWER-BOXES]` false, the '[flags]
// box-overload: post on …' line missing) on box-d3 and on box-p's door
// alike. A bare word no scope binds stays the word, as the walker reads it.
const elem_holes_bare_const_programs = [
	"[?const TB ('box-1', 'box-p')]\n[?def mk (\$x) [r n=[\$count TB] f=[\$first TB] x=\$x]]\n[\$mk 1]",
	"[?def mk (\$x) [r n=[\$count TB] x=\$x]]\n[?const TB ('box-1', 'box-p')]\n[\$mk 1]",
	"[?const TB ('box-1', 'box-p')]\n[?const B 'board']\n[?def flags (\$boxes) [?to-sequence [?for [in \$b \$boxes] [= \$bx [\$string \$b@box]] [yield [fault k=\$bx n=[\$count TB] act=[?if [= [\$count TB] 2] [then [\$concat 'post on ' \$B]] [else 'miss']]]]]]]\n[\$flags ([bx box='box-p'],)]",
	"[?def mk (\$x) [r k=foo x=\$x]]\n[\$mk 1]",
]

// the F-slots shape: the bare const handed to another module's def
const elem_holes_bare_const_lib = "[?def member scope=public pure [returns bool] (\$x \$xs)\n  [> [\$count [?to-sequence [?for [in \$y \$xs] [where [= [\$string \$y] [\$string \$x]]] [yield \$y]]]] 0]]\n"

const elem_holes_bare_const_main = "[?lib './c.cx' as=c]\n[?const B 'board']\n[?def flags (\$boxes) [?to-sequence [?for [in \$b \$boxes] [= \$bx [\$string \$b@box]] [yield [fault k=\$bx act=[?if [\$c:member \$bx TB] [then [\$concat 'post on ' \$B ': ' \$bx]] [else [\$concat \$bx ' miss']]]]]]]]\n[?const TB ('box-1', 'box-p', 'box-d3')]\n[\$flags ([bx box='box-p'],)]\n"

fn elem_holes_three_ways(cx string, dir string, prog string, label string) {
	walker := os.execute('cd ${os.quoted_path(dir)} && env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, '${label}: ${walker.output}'
	assert !walker.output.contains('unbound'), '${label}: ${walker.output}'
	compiled := os.execute('cd ${os.quoted_path(dir)} && env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	assert compiled.exit_code == 0, '${label}: ${compiled.output}'
	assert compiled.output == walker.output, '${label}: compiled ${compiled.output} vs walker ${walker.output}'
	native := os.execute('cd ${os.quoted_path(dir)} && env CX_NATIVE=sync ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	assert native.exit_code == 0, '${label}: ${native.output}'
	assert native.output == walker.output, '${label}: native ${native.output} vs walker ${walker.output}'
}

fn test_an_element_literal_reading_a_bare_const_answers_as_the_walker() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nehb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, src in elem_holes_bare_const_programs {
		prog := os.join_path(dir, 'b${i}.cx')
		os.write_file(prog, src + '\n') or { panic(err) }
		elem_holes_three_ways(cx, dir, prog, 'program ${i}')
		walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
		if i < 3 {
			assert walker.output.contains('n=2') || walker.output.contains("n='2'"), 'program ${i}: ${walker.output}'
		}
		if i == 3 {
			assert walker.output.contains('k=foo') || walker.output.contains("k='foo'"), 'program ${i}: ${walker.output}'
		}
	}
	os.write_file(os.join_path(dir, 'c.cx'), elem_holes_bare_const_lib) or { panic(err) }
	main := os.join_path(dir, 'main.cx')
	os.write_file(main, elem_holes_bare_const_main) or { panic(err) }
	elem_holes_three_ways(cx, dir, main, 'the F-slots shape')
	walker := os.execute('cd ${os.quoted_path(dir)} && env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(main)}')
	assert walker.output.contains('post on board: box-p'), walker.output
}

// the connector kit's refused (cx-platform-connector inbound-webhook-005): an element
// literal with attributes holds a `(…)` in a [?splice] whose member calls a sibling def
// of its module ([$su $r]). The run's env cannot make that call, and the err it answered
// sat inside the written sequence, which does not propagate it — so the compiled answer
// was `[hs [err … no callable "su"]]` where the walker answers `[hs [h value=10]]`
// (Retry-After '' where '10' was expected; merge 185's red).
const elem_holes_sibling_lib = "[?def g6 scope=public pure [returns element] (\$r::string)\n  [response status=1 [hs [?splice ([h value=[\$su \$r]])]]]]\n[?def g8 scope=public pure [returns element] (\$r::string)\n  [response status=1 [hs [?splice [?if [= \$r ''] [then ()] [else ([h value=[\$su \$r]])]]]]]]\n[?def su scope=public pure [returns int] (\$d::string) [\$str-to-int \$d]]\n"

const elem_holes_sibling_main = "[?lib './m.cx' as=m]\n[out [\$m:g6 '10'] [\$m:g8 '10']]\n"

fn test_an_element_literal_calling_a_sibling_def_in_a_spliced_sequence_answers_as_the_walker() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nehs_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'), elem_holes_sibling_lib) or { panic(err) }
	main := os.join_path(dir, 'main.cx')
	os.write_file(main, elem_holes_sibling_main) or { panic(err) }
	elem_holes_three_ways(cx, dir, main, 'the refused shape')
	compiled := os.execute('cd ${os.quoted_path(dir)} && env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(main)}')
	assert compiled.output.count('[h value=10]') == 2, compiled.output
}

// the SSO interop IdP's key (merge 185's test-sso-interop red): an element literal with
// a constant attribute and a call in its body reads no name, so it had no holes — and was
// evaluated in an empty MatchEnv{}, where the call's resolve_closure faulted (signal 11).
const elem_holes_no_name_call = "[?lib 'cx-stdlib/bytes']\n[?def k [returns element] () [key crv=\"P-256\" [d [\$bytes:from-hex \"e421\"]]]]\n[\$k]\n"

fn test_an_element_literal_with_a_call_and_no_names_answers_as_the_walker() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nehk_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'k.cx')
	os.write_file(prog, elem_holes_no_name_call) or { panic(err) }
	elem_holes_three_ways(cx, dir, prog, 'the IdP key shape')
	compiled := os.execute('cd ${os.quoted_path(dir)} && env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	assert compiled.output.contains('[d 0xe421]'), compiled.output
}
