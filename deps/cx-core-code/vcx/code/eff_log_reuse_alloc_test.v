module code

import time

// eff_log_reuse_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/443
// (an impure Ring-2 call costs 8-12 K instructions against ~3 K for a pure one).
// An effectful compiled run logs each impure call it makes (EffEntry: name,
// arguments, answer) so a bail's walker re-run answers them from the log. The
// run's first call sits in the run (e0); every later one was appended to a log
// the run made afresh, grown 1 -> 2 -> 4 -> 8 -> 16 a call at a time, and
// dropped when the run ended: about 31 entries' worth of copies a run of 11
// calls, the allocation volume that trips collections over a loop of runs
// (conn-b2's profile, 443#issuecomment PROFILE-443: 398 of ~920 samples of
// exec_call_e_a under the log's array_push).
//
// The count is deterministic: the same programs over 100 and over 1,100 runs,
// the thread's allocated bytes compared. `ten` makes 11 calls a run, `one` makes
// 1; eleven runs of `one` make the same calls as one run of `ten` and log none
// of them past e0, so a run of `ten` allocating more than eleven of `one` is the
// log's own allocation.

fn elr_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('elrone', 'elrone${u}').replace('elrten', 'elrten${u}')
}

const elr_prog = "[?lib 'cx-stdlib/io' as=io]\n" +
	'[?def elrone impure (\$h) [\$io:write-string \$h "x"]]\n' +
	'[?def elrten impure (\$h)\n' +
	'  [?let [= \$a [\$io:write-string \$h "x"]] [= \$b [\$io:write-string \$h "x"]] [= \$c [\$io:write-string \$h "x"]]\n' +
	'        [= \$d [\$io:write-string \$h "x"]] [= \$e [\$io:write-string \$h "x"]] [= \$f [\$io:write-string \$h "x"]]\n' +
	'        [= \$g [\$io:write-string \$h "x"]] [= \$i [\$io:write-string \$h "x"]] [= \$j [\$io:write-string \$h "x"]]\n' +
	'        [= \$k [\$io:write-string \$h "x"]]\n' +
	'    [\$io:write-string \$h "x"]]]\n'

// elr_alloc runs ARM (`elrone` / `elrten`) N times from a loop; the bytes the
// thread allocated and the compiled runs counted
fn elr_alloc(arm string, n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := elr_u(elr_prog + '[?let [= \$h [\$io:open "/dev/null" "w"]]\n' +
		'      [= \$xs [?to-sequence [?for [in \$q [\$range 1 ${n}]] [yield [\$${arm} \$h]]]]]\n' +
		'      [= \$z [\$io:close \$h]]\n' + '  [\$count \$xs]]')
	r0 := compiled_def_runs()
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	alloc := gc_thread_allocated() - a0
	return got.trim_space(), alloc, compiled_def_runs() - r0
}

fn elr_per_run(arm string) (u64, u64) {
	small, a_small, _ := elr_alloc(arm, 100)
	big, a_big, runs := elr_alloc(arm, 1100)
	assert small == '100', '${arm} 100: ${small}'
	assert big == '1100', '${arm} 1100: ${big}'
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	return extra / 1000, runs
}

fn test_an_effectful_run_of_eleven_calls_allocates_no_log_of_its_own() {
	if compiled_off_skip(@FN) {
		return
	}
	// one warm-up of each: the first eval's own one-time allocations
	elr_alloc('elrone', 10)
	elr_alloc('elrten', 10)
	one, runs_one := elr_per_run('elrone')
	ten, runs_ten := elr_per_run('elrten')
	assert runs_one >= 1000, 'elrone did not run on the compiled tree (${runs_one} compiled runs)'
	assert runs_ten >= 1000, 'elrten did not run on the compiled tree (${runs_ten} compiled runs)'
	log := if ten > 11 * one { ten - 11 * one } else { u64(0) }
	// a fresh log a run is at least 16 entries' copies (its last array alone)
	assert log < 4 * sizeof(EffEntry), 'a run of 11 impure calls allocated ${ten} B, 11 runs of one call ${11 * one} B: ${log} B a run beyond the calls (EffEntry ${sizeof(EffEntry)} B) — the run allocates its call log'
}
