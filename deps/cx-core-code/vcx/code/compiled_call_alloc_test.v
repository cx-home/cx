module code

import time

// compiled_call_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux one worker, 4.3x Python 3.12 on fix 5). A compiled call of a def
// from a compiled body (exec_call_d_args -> run_compiled_y) is one call per
// fannkuch-redux flip and rotation. box-p's profile of a loop of 60,000,000 such calls
// of a one-line def (dev2b-cc297b, kit cx-dev2b297-syms): a tenth of the loop's
// samples were a 9-byte heap block run_compiled_y made at every run, and the
// collections it brought — the run's state (CRun) held an EffEntry whose `args`
// field had no default, so V built an empty array literal (one heap block) for it
// at every run, effectful or not.
//
// The count is deterministic: the same program over 1,000 and over 101,000 calls,
// the thread's allocated bytes compared. A run of a pure def's compiled body
// allocates nothing of its own.

// cca_u names the program's defs afresh for this run (as compiled_join_slices_test's
// jsl_u): a def an earlier process ran natively turns native at its first call.
fn cca_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('step', 'step${u}').replace('walk', 'walk${u}')
}

fn cca_alloc(n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cca_u('[?def step (\$a) [+ \$a 1]]\n' +
		'[?def walk (\$n) [?loop [= \$i 0] [?if [= \$i \$n] [then [break \$i]] [else [continue [\$step \$i]]]]]]\n' +
		'[\$walk ${n}]')
	r0 := compiled_def_runs()
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	alloc := gc_thread_allocated() - a0
	return got.trim_space(), alloc, compiled_def_runs() - r0
}

fn test_a_compiled_call_of_a_pure_def_allocates_nothing_per_call() {
	if compiled_off_skip(@FN) {
		return
	}
	// one warm-up: the first eval's own one-time allocations (module loads, tables)
	cca_alloc(10)
	small, a_small, _ := cca_alloc(1000)
	big, a_big, runs := cca_alloc(101_000)
	assert small == '1000', small
	assert big == '101000', big
	// each def's compiled runs are counted up to compiled_runs_cap (65,536)
	assert runs >= 60_000, 'the calls did not run on the compiled tree (${runs} compiled runs)'
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	// 100,000 more calls: a block per call is >= 1.6 MB; a few collections' own
	// bookkeeping stays well under 128 KB
	assert extra < 128 * 1024, '100,000 more compiled calls allocated ${extra} B more (${extra / 100_000} B a call): the run allocates per call'
}
