module code

import os
import cx

// compiled_kernel_tier_on_test.v — https://github.com/cx-home/cx-core-code/issues/342: the
// compact tier (compiled_kernel.v, https://github.com/cx-home/cx-core-code/issues/308) landed
// gated per process — kernel_env_ok refused every kernel run while the native tier was on —
// so in default mode a def native code does not answer (no unit yet, a build pending, a flat
// def `cx run` keeps off native, a declined def) ran on the plain compiled tree: yone's
// one-field int step 1.70 ms with the tier on against 0.53 ms with CX_NATIVE=0 (macOS box-2,
// pc341-p2a). The def-entry site (run_compiled_y) now asks the native tier first and runs the
// kernel when it answers none; the five in-run sites stay as they were.
//
// Red on core main 7732c2581 (box-2 STREAMS/state/measure/pc341/p3/k1/red3.log): with the tier
// on the loop def's kernel ran 0 times (tier off: it runs), and the guard's def no kernel run.

const ckt_loop = '[?def runi (\$a \$b) [?loop [= \$k 0] [= \$s 0]\n' +
	'  [?if [= \$k 2000] [then [break \$s]]\n' +
	'    [else [continue [+ \$k 1] [+ \$s [- \$a.x \$b.x]]]]]]]\n' +
	'[?def mki (\$x) {x: \$x, y: 1, z: 2}]\n' +
	'[?let [= \$a [\$mki 3]] [= \$b [\$mki 1]]\n' +
	'  [+ [\$runi \$a \$b] [\$runi \$a \$b] [\$runi \$a \$b] [\$runi \$a \$b] [\$runi \$a \$b]]]'

// a loop def whose kernel inlines a callee def (CKernel.cds: dx)
const ckt_inline = '[?def dx (\$a \$b) [- \$a.x \$b.x]]\n' +
	'[?def outer (\$a \$b) [?loop [= \$k 0] [= \$s 0]\n' +
	'  [?if [= \$k 2000] [then [break \$s]]\n' +
	'    [else [continue [+ \$k 1] [+ \$s [\$dx \$a \$b]]]]]]]\n' +
	'[?def mkj (\$x) {x: \$x, y: 1, z: 2}]\n' +
	'[?let [= \$a [\$mkj 3]] [= \$b [\$mkj 1]]\n' +
	'  [+ [\$outer \$a \$b] [\$outer \$a \$b] [\$outer \$a \$b] [\$outer \$a \$b] [\$outer \$a \$b]]]'

struct CktRun {
	got  string
	runs u64
}

// ckt_run evaluates prog with the native tier on (as a default `cx run` reads it, the
// test's g_native_try_off false) or off, and counts the kernel's runs
fn ckt_run(prog string, tier_on bool) CktRun {
	caps_set_all()
	effects_trace_disable()
	// a cache of its own: a def's shape learned by an earlier process (the native tier's
	// disk seed) would make it native at its first call
	cache := os.join_path(os.temp_dir(), 'ckt_${os.getpid()}')
	os.mkdir_all(cache) or {}
	os.setenv('XDG_CACHE_HOME', cache, true)
	g_native_try_off = !tier_on
	g_kernel_off = false
	g_kernel_probe = true
	g_kernel_runs = 0
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_kernel_probe = false
	g_native_try_off = false
	return CktRun{
		got:  got.trim_space()
		runs: g_kernel_runs
	}
}

fn test_a_loop_def_native_code_does_not_answer_runs_its_kernel_with_the_tier_on() {
	if compiled_off_skip(@FN) {
		return
	}
	if native_off {
		// CX_NATIVE=0 (the code readers' n0 run): the tier is off for the process, there is
		// no tier-on run to read
		return
	}
	off := ckt_run(ckt_loop, false)
	on := ckt_run(ckt_loop, true)
	assert !on.got.starts_with('ERR'), on.got
	assert on.got == off.got, 'tier on answered ${on.got}, tier off ${off.got}'
	assert off.runs > 0, 'the kernel never ran with the tier off (${off.got})'
	// five calls: the kernel is built after kernel_min_runs tree runs, so at least the
	// last three are the kernel's — the tier on as with it off
	assert on.runs >= 3, 'with the native tier on and no unit the kernel ran ${on.runs} times (tier off: ${off.runs})'
}

// with the tier on no kernel run swallows another def's native try (design-core341a 06:02):
// a def-entry kernel that inlined a def leaves the call to the tree, whose call of the callee
// is tried and noted; with the tier off it runs as before
fn test_with_the_tier_on_a_kernel_that_inlined_a_def_does_not_run() {
	if compiled_off_skip(@FN) {
		return
	}
	if native_off {
		// CX_NATIVE=0 (the code readers' n0 run): the tier is off for the process, there is
		// no tier-on run to read
		return
	}
	off := ckt_run(ckt_inline, false)
	on := ckt_run(ckt_inline, true)
	assert !on.got.starts_with('ERR'), on.got
	assert on.got == off.got, 'tier on answered ${on.got}, tier off ${off.got}'
	assert off.runs >= 3, 'the inlining kernel ran ${off.runs} times with the tier off'
	assert on.runs == 0, 'with the tier on a kernel that inlined a def ran ${on.runs} times'
}

// the guard (2) of the design (https://github.com/cx-home/cx-core-code/issues/342#issuecomment-7436531148):
// calls the kernel answers with the tier on still teach the native tier — the def's answer
// is noted (native_note: its unit's answer type) and, once the def is hot, the native try
// made ahead of the kernel starts its unit's build. A kernel answering ahead of the try (or
// with no note) would leave the def untried for good.
fn test_kernel_answered_calls_still_note_the_answer_and_start_the_unit() {
	if native_off {
		// CX_NATIVE=0 (the code readers' n0 run): the tier is off for the process, there is
		// no tier-on run to read
		return
	}
	p := cx.parse_program('[?loop [= \$k 0] [= \$s 0] [?if [= \$k 50] [then [break \$s]] [else [continue [+ \$k 1] [+ \$s [- \$a \$b]]]]]]') or {
		panic('parse failed: ${err}')
	}
	mut ds := &Scope{}
	cd := compile_def(['a', 'b'], []ParamSpec{}, p.body, ds)
	assert !isnil(cd) && !isnil(cd.root), 'the loop did not compile'
	caps_set_all()
	effects_trace_disable()
	cache := os.join_path(os.temp_dir(), 'ckt_g_${os.getpid()}')
	os.mkdir_all(cache) or {}
	os.setenv('XDG_CACHE_HOME', cache, true)
	mut env := MatchEnv{
		scope: ds
		state: &ProgramState{}
	}
	cap := map[string]cx.Node{}
	g_native_try_off = false
	g_kernel_probe = true
	g_kernel_runs = 0
	mut answers := []string{}
	for _ in 0 .. 72 {
		v := run_compiled(cd, ds, &cap, [cx.mk_int(3), cx.mk_int(1)], mut env) or { cx.mk_string('BAIL') }
		answers << render_canonical(v)
	}
	runs := g_kernel_runs
	g_kernel_probe = false
	assert answers.all(it == '100'), 'the loop answered ${answers}'
	assert runs > 0, 'the kernel never answered with the tier on'
	assert cd.native.rtried, 'no call noted the def\'s answer (native_note) while the kernel answered ${runs} calls'
	assert native_state(cd) != 0, 'the def ran ${cd.runs} times (hot at 64, the default mode) and the native try never started its unit'
}
