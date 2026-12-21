module code

import os
import time

// compiled_step_effect_test.v — https://github.com/cx-home/cx-core-code/issues/308
// (fasta interpreted: 1.160x CPython's time on box-2 with the draws at 0.91x of
// its instructions). fasta's fold hands every line to a step it was given, and
// the step run.cx gives it writes the line: `[?fn (\$_ \$line)
// [\$io:write-string \$out \$line]]`. `io:write-string` is an impure def (an io
// handle verb's forwarder), so the step's compiled body bailed at it, the fold
// step's compiled body bailed at the step, and each line's work around its
// draws — the let, the record, the two closure calls, the write — ran on the
// walker: 42,000 instructions a line, as much as its sixty draws.
//
// With native code answering no call (the issue's cell is CX_NATIVE=0) both
// bodies run compiled: the forwarder's call is made and logged in an effectful
// run (exec_call_fwd_e), and the step's body runs inside the fold step's run
// (exec_call_l_eff). A bail after a line was written re-runs the step on the
// walker with the log armed: the line is not written twice.
//
// RED on 00de5a69: the test does not build (no g_eff_nested); the lines there
// are written by the walker (0 closure calls made inside a compiled run).

fn se_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	mut p := prog
	for name in ['semark', 'seeach', 'seout', 'secumul', 'sedraw', 'sedrawout', 'sedrawtext'] {
		p = p.replace('[?def ${name} ', '[?def ${name}${u} ').replace('[\$${name} ', '[\$${name}${u} ').replace('\$${name} ',
			'\$${name}${u} ')
	}
	return p
}

struct SeRun {
	got    string
	nested u64
	kruns  u64
	bytes  u64
}

// se_run evaluates prog with native code answering no call
fn se_run(prog string) SeRun {
	caps_set_all()
	effects_trace_disable()
	p := se_u(prog)
	g_native_try_off = true
	g_kernel_probe = true
	g_kernel_runs = 0
	g_eff_nested = 0
	a0 := gc_thread_allocated()
	got := eval_code('', p, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_kernel_probe = false
	g_native_try_off = false
	return SeRun{
		got:    got.trim_space()
		nested: g_eff_nested
		kruns:  g_kernel_runs
		bytes:  a
	}
}

fn se_tmp(tag string) string {
	return os.join_path(os.temp_dir(), 'cx-step-effect-${tag}-${os.getpid()}-${time.sys_mono_now()}.txt')
}

// every line goes to the step; every fiftieth line the fold step then calls an
// impure def it was handed as a value — a call the compiled body leaves to the
// walker (exec_call_l: an impure closure bails), AFTER the line was written
const se_each = "[?lib 'cx-stdlib/io' as=io]\n" +
	'[?def semark impure (\$h \$s) [?let [= \$w [\$io:write-string \$h \$s]] 7]]\n' +
	'[?def seeach (\$acc \$step \$n \$mk \$h)\n' +
	'  [?reduce [\$range 1 \$n] [using [?fn (\$state \$at)\n' +
	"     [?let [= \$line [\$concat 'line ' [cast \$at :string]]]\n" +
	'       {acc: [\$step \$state.acc [\$concat \$line "\\n"]],\n' +
	'        seen: [+ \$state.seen [?if [= [% \$at 50] 0] [then [\$mk \$h "mark\\n"]] [else 1]]]}]]]\n' +
	'     [init {acc: \$acc, seen: 0}]]]\n' +
	'[?def seout impure (\$path \$n)\n' +
	'  [?let [= \$out [\$io:open \$path "w"]]\n' +
	'        [= \$end [\$seeach null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$n \$semark \$out]]\n' +
	'    [?let [= \$c [\$io:close \$out]] \$end.seen]]]\n'

fn se_each_text(n int) string {
	mut s := ''
	for i in 1 .. n + 1 {
		s += 'line ${i}\n'
		if i % 50 == 0 {
			s += 'mark\n'
		}
	}
	return s
}

fn test_a_line_handed_to_a_writing_step_is_written_inside_the_compiled_run() {
	if compiled_off_skip(@FN) {
		return
	}
	path := se_tmp('each')
	defer {
		os.rm(path) or {}
	}
	n := 400
	run := se_run(se_each + '[\$seout "${path}" ${n}]')
	assert run.got == '${(n - n / 50) + 7 * (n / 50)}', run.got
	text := os.read_file(path) or { 'UNREAD ${err.msg()}' }
	assert text == se_each_text(n), 'the file holds ${text.len} bytes, not the ${se_each_text(n).len} of ${n} lines each written once and a mark after every fiftieth'
	assert run.nested >= u64(n - 16), 'the step ran inside the fold step\'s compiled run for ${run.nested} of ${n} lines'
}

fn test_a_bail_after_the_write_does_not_write_the_line_twice() {
	// every line's fold step bails after its line was written: the mark's def
	// is called on every line (the walker re-runs each step with the log)
	path := se_tmp('bail')
	defer {
		os.rm(path) or {}
	}
	prog := se_each.replace('[= [% \$at 50] 0]', '[> \$at 0]')
	run := se_run(prog + '[\$seout "${path}" 40]')
	assert run.got == '${7 * 40}', run.got
	text := os.read_file(path) or { 'UNREAD ${err.msg()}' }
	mut want := ''
	for i in 1 .. 41 {
		want += 'line ${i}\nmark\n'
	}
	assert text == want, 'a step that bails after its write wrote\n${text}'
}

// fasta as run.cx runs it: the draws' fold in the fold step that hands its line
// to the writing step
const se_iub = "(('a', 0.27e0), ('c', 0.12e0), ('g', 0.12e0), ('t', 0.27e0), ('B', 0.02e0), ('D', 0.02e0), ('H', 0.02e0), ('K', 0.02e0), ('M', 0.02e0), ('N', 0.02e0), ('R', 0.02e0), ('S', 0.02e0), ('V', 0.02e0), ('W', 0.02e0), ('Y', 0.02e0))"

const se_draw = "[?lib 'cx-stdlib/io' as=io]\n" + '[?const im 139968]\n' +
	'[?def secumul (\$table)\n' +
	'  [?to-sequence [?zip [?drop 1 [?scan \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]\n' +
	'                      [?for [in \$row \$table] [yield [\$nth \$row 1]]]]]]\n' +
	'[?def sedraw (\$acc \$step \$table \$lines \$width \$seed)\n' +
	'  [?let [= \$rows [\$secumul \$table]]\n' +
	'    [?reduce [\$range 1 \$lines] [using [?fn (\$state \$at)\n' +
	'      [?let [= \$line [?reduce [\$range 1 \$width] [using [?fn (\$line \$_)\n' +
	'                       [?let [= \$s [% [+ [* \$line.seed 3877] 29573] \$im]] [= \$r [/ [cast \$s :float] [cast \$im :float]]]\n' +
	'                         {seed: \$s,\n' +
	'                          text: [\$concat \$line.text [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]}]]]\n' +
	"                     [init {seed: \$state.seed, text: ''}]]]\n" +
	'        {acc: [\$step \$state.acc [\$concat \$line.text "\\n"]], seed: \$line.seed}]]]\n' +
	'      [init {acc: \$acc, seed: \$seed}]]]]\n' +
	'[?def sedrawout impure (\$path \$table \$lines \$width \$seed)\n' +
	'  [?let [= \$out [\$io:open \$path "w"]]\n' +
	'        [= \$end [\$sedraw null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$table \$lines \$width \$seed]]\n' +
	'    [?let [= \$c [\$io:close \$out]] \$end.seed]]]\n' +
	'[?def sedrawtext (\$table \$lines \$width \$seed)\n' +
	"  [?let [= \$end [\$sedraw '' [?fn (\$text \$line) [\$concat \$text \$line]] \$table \$lines \$width \$seed]] \$end.acc]]\n"

fn test_fastas_lines_are_drawn_and_written_inside_the_compiled_run() {
	if compiled_off_skip(@FN) {
		return
	}
	path := se_tmp('draw')
	defer {
		os.rm(path) or {}
	}
	lines := 300
	out := se_run(se_draw + '[\$sedrawout "${path}" ${se_iub} ${lines} 60 42]')
	assert !out.got.starts_with('ERR'), out.got
	text := os.read_file(path) or { 'UNREAD ${err.msg()}' }
	// the same lines folded into one text by a step that makes no effect
	pure := se_run(se_draw + '[\$sedrawtext ${se_iub} ${lines} 60 42]')
	assert text.len == lines * 61, 'the file holds ${text.len} bytes of ${lines} lines of 60 letters'
	assert pure.got.contains(text[..61 * 3].trim_space().split('\n')[2]), 'the written lines are not the lines the pure fold answers'
	assert out.nested >= u64(lines - 16), 'the writing step ran inside the fold step\'s compiled run for ${out.nested} of ${lines} lines'
	assert out.kruns >= u64(lines * 60 - 1200), 'the draw\'s kernel ran ${out.kruns} of ${lines * 60} draws inside the compiled fold step'
}

fn test_a_written_line_costs_a_bounded_allocation() {
	if compiled_off_skip(@FN) {
		return
	}
	// 2,000 more lines, differenced: the walker's line (its frames, the
	// record, the two calls' environments) allocated several KB a line
	p1 := se_tmp('a1')
	p2 := se_tmp('a2')
	defer {
		os.rm(p1) or {}
		os.rm(p2) or {}
	}
	a := se_run(se_draw + '[\$sedrawout "${p1}" ${se_iub} 200 60 42]')
	b := se_run(se_draw + '[\$sedrawout "${p2}" ${se_iub} 2200 60 42]')
	per := (i64(b.bytes) - i64(a.bytes)) / 2000
	println('a written line of 60 draws allocates ${per} B')
	assert per < 1000, 'a written line of 60 draws allocates ${per} B (bound 1,000; 633 with the line compiled, 1,732 with the fold step on the walker)'
}

// https://github.com/cx-home/cx-core-code/issues/432 (DESIGN-432 S1,
// issuecomment-7670456445): the fasta rows above run with native code
// answering no call; the issue's program runs at default settings, native
// on. There the writing step's forwarder call is refused inside the fold
// step's walker fallback while the run goes on to close the handle: on core
// main 976c95983 the cx binary writes 0 bytes and answers CXER0001. This arm
// runs the same program with native code left as the run finds it
fn se_run_native(prog string) SeRun {
	caps_set_all()
	effects_trace_disable()
	p := se_u(prog)
	g_native_try_off = false
	g_eff_nested = 0
	got := eval_code('', p, 'cx') or { 'ERR ${err.msg()}' }
	return SeRun{
		got:    got.trim_space()
		nested: g_eff_nested
	}
}

fn test_fastas_lines_are_written_whole_with_native_on() {
	path := se_tmp('drawnat')
	defer {
		os.rm(path) or {}
	}
	lines := 300
	out := se_run_native(se_draw + '[\$sedrawout "${path}" ${se_iub} ${lines} 60 42]')
	text := os.read_file(path) or { 'UNREAD ${err.msg()}' }
	assert out.got == '2778', 'native on: the run answered ${out.got#[..200]} (the file ${text.len} bytes)'
	assert text.len == lines * 61, 'native on: the file holds ${text.len} bytes, not the ${lines * 61} of ${lines} lines of 60 letters'
	pure := se_run(se_draw + '[\$sedrawtext ${se_iub} ${lines} 60 42]')
	assert pure.got.contains(text[..61 * 3].trim_space().split('\n')[2]), 'native on: the written lines are not the lines the pure fold answers'
}
