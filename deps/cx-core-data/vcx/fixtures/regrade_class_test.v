module fixtures

import os

// regrade_class_test.v — the profile gate's RE-GRADE classifier
// (#1473 the HANG, #1479 the grader-side spawn crash).
//
// Both issues are the same shape: the binary lane recorded a failure that was
// not the case's. #1473 — `code.cxd/program-fn-010-fn-not-serializable[bin]`
// ran 120 s and was SIGKILLed on a head whose diff touched neither the loader
// nor the fn path, under a 15-minute load average of 30; re-run in isolation
// on the SAME binary it exited in under a second, 25 times out of 25. #1479 —
// the grader's own fork crashed with SIGSEGV inside `os.execve`'s argument
// array push while spawning `supervise.cxd/sup-014[bin]`, under a 15-minute
// load average of 38.8, while 4920 other binary cases spawned the same way in
// the same run and the gate has no re-grade for either.
//
// The classifier decides which readings get a second, serial look. The row
// that matters most is the third: a case program that segfaults ON ITS OWN is
// a real failure and must NEVER be re-graded into a pass. A retry that cannot
// tell the two apart is a skipped case wearing a retry's clothes.

fn test_regrade_class_takes_a_hang() {
	assert regrade_class(true, 0, '') == 'HANG'
	// a hang is a hang whatever the rc reads
	assert regrade_class(true, 1, 'anything') == 'HANG'
}

fn test_regrade_class_takes_a_grader_side_spawn_crash() {
	trace := '1   profile_gate_cli   builtin__alloc_array_data_uninit + 28
3   profile_gate_cli   builtin__array_ensure_cap + 436
4   profile_gate_cli   builtin__array_push + 208
5   profile_gate_cli   os__execve + 356
6   profile_gate_cli   os__Process_unix_spawn_process + 748
9   profile_gate_cli   main__run_bin_isolated_tmp + 552'
	assert regrade_class(false, 139, trace) == 'SPAWN-CRASH'
	assert spawn_crash_class(139, trace)
}

fn test_a_case_program_segfaulting_on_its_own_is_never_regraded() {
	// SIGSEGV with no spawn frame: the PROGRAM crashed, which is exactly what
	// the binary lane exists to catch. Retrying it would turn a real failure
	// into a flake.
	own := '1   cx   main__eval + 120
2   cx   main__main + 44'
	assert !spawn_crash_class(139, own)
	assert regrade_class(false, 139, own) == ''
}

fn test_ordinary_readings_are_not_regraded() {
	assert regrade_class(false, 0, '') == ''
	assert regrade_class(false, 1, 'expected err') == ''
	assert regrade_class(false, 2, '') == ''
	// a non-139 exit never enters the spawn class, whatever its stderr says
	assert !spawn_crash_class(1, 'os__execve + 356')
	assert !spawn_crash_class(0, 'os__Process_unix_spawn_process')
}

fn test_the_load_is_readable_for_the_log_line() {
	// #1473(b) / #1479: the load average is recorded beside a HANG or a
	// re-grade so the next row is classifiable from the log alone.
	l := load_1m_str()
	assert l.len > 0
}

fn test_slurp_both_does_not_deadlock_on_a_large_stderr(){
	// #1473's ROOT, reproduced deterministically: a child that writes far more
	// than the 64 KB stderr pipe buffer AND writes stdout. Draining stdout to
	// EOF first — what the profile gate did — blocks the child in write() on
	// stderr and the parent in read() on stdout, and neither moves again.
	//
	// Without slurp_both this test HANGS rather than fails, which is the same
	// thing the gate saw for 120 s; with it, both streams come back whole.
	mut pr := os.new_process('/bin/sh')
	pr.set_args(['-c', 'i=0; while [ \$i -lt 4000 ]; do printf "%s\\n" "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" >&2; i=\$((i+1)); done; printf "%s\\n" done'])
	pr.set_redirect_stdio()
	pr.run()
	os.fd_close(pr.stdio_fd[0])
	out, errs := slurp_both(pr.stdio_fd[1], pr.stdio_fd[2])
	pr.wait()
	assert out.trim_space() == 'done'
	// 4000 lines of 41 bytes is ~164 KB — more than twice the pipe buffer.
	assert errs.len > 150_000, 'stderr came back short: ${errs.len}'
}
