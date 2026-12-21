module main

import os
import testenv

// native_env_read_effect_test.v — cx-private#2047 (the cx pivots queries'
// checksum helper cb-out) and cx-private#2055 (the effect unit's refusal). A
// read of the process's environment — `[$env:var-or-default N D]` and the
// other env:var* readers, or their builtins called directly — acts nothing, so
// running the def again from its start reads the same and writes nothing
// twice. On merged head e81047d88 (core 5bb7e93e) every one of the 37 TPC-H /
// H2O queries built with `cx build --native` listed, under
// CX_NATIVE_STRICT=list, 'fell back at cb-out …: an impure def ran on the
// walker: refused at an effect call beside a compiled-tree node (…) that may
// leave the run (cx-private#2055)': cb-out's one effect is
// [$env:var-or-default "CB_CK" "0"]. A def whose only effect is such a read
// was also refused at 'a catching form beside an effect call' ([?else] /
// kind-of beside it). Built with `cx build --native --native-only` such a def
// writes an executable and answers the walker's answer under
// CX_NATIVE_STRICT=list, with the variable set and unset. A def with an effect
// that acts (a line written) stays refused as before.

fn ner_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

// ner_walk: the walker's answer (and CX_NATIVE=0's, which must equal it) of
// SRC under the variables ENVS (`NAME=VALUE ...`, '' for none)
fn ner_walk(name string, src string, envs string) string {
	cx := testenv.cx_bin()
	walker := os.execute('env ${envs} CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert walker.exit_code == 0, '${name} walker [${envs}]: ${walker.output}'
	interp := os.execute('env ${envs} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
	assert interp.exit_code == 0, '${name} CX_NATIVE=0 [${envs}]: ${interp.output}'
	assert interp.output.trim_space() == walker.output.trim_space(), '${name} CX_NATIVE=0 ${interp.output} vs walker ${walker.output}'
	return walker.output.trim_space()
}

// ner_build: SRC built with `cx build --native` (ONLY: --native-only) in a
// fresh directory; answers the executable's path and the build's output
fn ner_build(name string, src string, only bool) (string, string, int) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-ner-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	flag := if only { '--native --native-only' } else { '--native' }
	b := os.execute("perl -e 'alarm 600; exec @ARGV' env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build ${flag} --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}")
	return out, b.output, b.exit_code
}

// ner_run: the executable OUT under CX_NATIVE_STRICT=list and ENVS — its
// answer (stdout), the list (stderr) and its exit code
struct NerRun {
	answer string
	list   string
	code   int
}

fn ner_run(out string, envs string) NerRun {
	errf := out + '.list'
	r := os.execute("perl -e 'alarm 120; exec @ARGV' env ${envs} HOME=${os.quoted_path(os.dir(out))} CX_NATIVE_STRICT=list ${os.quoted_path(out)} 2>${os.quoted_path(errf)}")
	list := os.read_file(errf) or { '' }
	return NerRun{
		answer: r.output.trim_space()
		list:   list
		code:   r.exit_code
	}
}

// ner_check: SRC builds under --native-only (no 'fell back' line) and its
// executable answers the walker's answer under each of ENVS with no fallback
fn ner_check(name string, src string, envs []string, wants []string) {
	mut walked := []string{}
	for i, e in envs {
		w := ner_walk(name, src, e)
		assert w == wants[i], '${name} walker [${e}]: ${w}'
		walked << w
	}
	if !ner_kit() {
		return
	}
	out, bo, brc := ner_build(name, src, true)
	defer {
		os.rmdir_all(os.dir(out)) or {}
	}
	assert !bo.contains('fell back'), '${name} fell back: ${bo}'
	assert brc == 0, '${name} --native-only build: ${bo}'
	for i, e in envs {
		run := ner_run(out, e)
		assert !run.list.contains('fell back'), '${name} [${e}] strict run fell back: ${run.list}'
		assert run.code == 0, '${name} [${e}] strict run: ${run.answer} ${run.list}'
		assert run.answer == walked[i], '${name} [${e}] native ${run.answer} vs walker ${walked[i]}'
	}
}

// cb-out's shape: the variable read first, then a branch on it; the branch
// holds a catching form ([?else]) — refused beside the read before
fn test_env_var_or_default_beside_a_catching_form_runs_native() {
	src := "[?lib 'cx-stdlib/env' as=env]
[?def out impure (\$a \$b) [?if [= [\$env:var-or-default 'NER_CK' '0'] '1'] [then [?else [\$idiv \$a \$b] -1]] [else [+ \$a \$b]]]]
[?def main impure (\$a \$b) {x: [\$out \$a \$b], y: [\$out \$b \$a]}]
[\$main 7 2]"
	ner_check('vod', src, ['', 'NER_CK=1', 'NER_CK=0'], ['{x: 9, y: 9}', '{x: 3, y: 0}', '{x: 9, y: 9}'])
}

// the other readers of a variable — has-var, var-int (its default and a set
// value), var-bool — and the builtin env-var-or-default called by its own name
fn test_every_env_var_reader_runs_native() {
	src := "[?lib 'cx-stdlib/env' as=env]
[?def a impure (\$x) [?if [\$env:has-var 'NER_CK'] [then [?else [\$idiv \$x 2] -1]] [else \$x]]]
[?def b impure (\$x) [+ [\$env:var-int 'NER_N' 5] [?else [\$idiv \$x 2] -1]]]
[?def c impure (\$x) [?if [= [\$env-var-or-default 'NER_CK' '0'] '1'] [then [?else [\$idiv \$x 3] -1]] [else 0]]]
[?def d impure (\$x) [?if [\$env:var-bool 'NER_B' false] [then [?else [\$idiv \$x 4] -1]] [else 1]]]
[?def main impure (\$x) {a: [\$a \$x], b: [\$b \$x], c: [\$c \$x], d: [\$d \$x]}]
[\$main 12]"
	ner_check('readers', src, ['', 'NER_CK=1 NER_N=7 NER_B=true'], ['{a: 12, b: 11, c: 0, d: 1}',
		'{a: 6, b: 13, c: 4, d: 3}'])
}

// cb-out itself (bench/pivots): the read beside the checksum's fold over a
// record's values (a compiled-tree node). The def is no longer refused whole
// for the read (no cx-private#2055 line, no 'an impure def ran on the walker'
// line) and answers the walker's answer, the variable set and unset
fn test_pivots_cb_out_is_not_refused_for_its_env_read() {
	src := "[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/map' as=cbmap]
[?def cb-cell (\$v) [?if [= [\$kind-of \$v] :float] [then \$v] [else 0.0e0]]]
[?def cb-ck (\$rows) [?str \"{[\$count \$rows]} {[?reduce \$rows [using [?fn (\$a \$r) [+ \$a [?reduce [\$cbmap:values \$r] [using [?fn (\$b \$v) [+ \$b [\$cb-cell \$v]]]] [init 0.0e0]]]]] [init 0.0e0]]}\"]]
[?def cb-out impure (\$rows) [?if [= [\$env:var-or-default 'CB_CK' '0'] '1'] [then [\$cb-ck \$rows]] [else [?str \"{[\$count \$rows]} -\"]]]]
[?let [= \$ans ({revenue: 1.5e0, n: 2.25e0},)] [\$cb-out \$ans]]"
	envs := ['', 'CB_CK=1']
	wants := ["'1 -'", "'1 3.75e0'"]
	mut walked := []string{}
	for i, e in envs {
		w := ner_walk('cbout', src, e)
		assert w == wants[i], 'cbout walker [${e}]: ${w}'
		walked << w
	}
	if !ner_kit() {
		return
	}
	out, bo, brc := ner_build('cbout', src, false)
	defer {
		os.rmdir_all(os.dir(out)) or {}
	}
	assert brc == 0, 'cbout --native build: ${bo}'
	for i, e in envs {
		run := ner_run(out, e)
		assert !run.list.contains('cx-private#2055'), 'cbout [${e}] refused for its read: ${run.list}'
		assert !run.list.contains('an impure def ran on the walker'), 'cbout [${e}]: ${run.list}'
		assert run.answer == walked[i], 'cbout [${e}] native ${run.answer} vs walker ${walked[i]}'
	}
}

// an effect that acts (a line written) beside a catching form stays refused:
// the def runs on the walker, its line written once, and the list names it.
// The def is called at its own 'eff' site, never inlined into the top-level
// form, so the form stays native and the fall names w
// (https://github.com/cx-home/cx-private/issues/2188: inlined, its [?else]
// refused the whole form, and the list named the form, not the def)
fn test_an_acting_effect_beside_a_catching_form_stays_refused() {
	src := "[?lib 'cx-stdlib/env' as=env]
[?def w impure (\$x) [?let [= \$u [\$env:write-line 'w']] [?else [\$idiv \$x 2] -1]]]
[\$w 12]"
	want := ner_walk('acts', src, '')
	assert want == 'w\n6', 'acts walker: ${want}'
	if !ner_kit() {
		return
	}
	out, bo, brc := ner_build('acts', src, false)
	defer {
		os.rmdir_all(os.dir(out)) or {}
	}
	assert brc == 0, 'acts --native build: ${bo}'
	run := ner_run(out, '')
	assert run.list.contains('fell back at w (called at 3:') && run.list.contains('ran on the walker'), 'acts: ${run.list}'
	assert !run.list.contains('fell back at a top-level form'), 'acts: the top-level form was refused: ${run.list}'
	assert run.answer == want, 'acts native ${run.answer} vs walker ${want}'
}
