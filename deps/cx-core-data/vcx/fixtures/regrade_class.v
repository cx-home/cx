module fixtures

import os

// regrade_class.v — which readings of a binary-lane case get a SECOND, serial
// look before they are recorded (#1473, #1479).
//
// The profile gate's binary lane spawns about 8,000 short-lived children per
// run and records what each one answered. Twice in one week it recorded a
// failure that was not the case's:
//
//   * #1473 — `code.cxd/program-fn-010-fn-not-serializable[bin]` ran 120 s and
//     was SIGKILLed under a 15-minute load average of 30. The case is two
//     lines and cannot loop; the head's diff touched neither the loader nor
//     the fn path; re-run in isolation on the SAME binary it exited in under a
//     second, 25 times out of 25. A process that neither exits nor fails for
//     120 s on a program that cannot loop is #973's class — a runtime hang
//     under scheduler pressure.
//   * #1479 — the grader's own fork crashed with SIGSEGV inside `os.execve`'s
//     argument-array push while spawning `supervise.cxd/sup-014[bin]`, under a
//     15-minute load average of 38.8. It is not the case: 4,920 other binary
//     cases spawned the same way in the same run. The crash is in the
//     SPAWNER, before the case's program ever started.
//
// Neither is a bound to loosen and neither is a case to skip: the re-graded
// case still has to pass on its second reading, and a second HANG or a second
// spawn crash is recorded exactly as the first one was. What the re-grade buys
// is that the gate stops reporting the box's load as the tree's defect.
//
// THE LINE THIS MUST NOT CROSS. Only a reading that says nothing about the
// case is re-taken. An ordinary non-zero exit, a mismatched output, and a case
// program that crashes ON ITS OWN are the gate's verdicts and they stand on
// the first reading — which is why `spawn_crash_class` asks for the SPAWN
// frames and not merely for signal 11.

// spawn_crash_class reports whether a SIGSEGV reading came from the grader's
// own spawn path rather than from the case's program (#1479).
//
// rc 139 is 128 + SIGSEGV, which is how a shell-visible exit reports the
// signal. The frames are V's own: `os.execve` is where the child, already
// forked, builds the argument array and crashes; `unix_spawn_process` is its
// caller. A crash anywhere else — including in the case's own `cx` — is the
// program's and is recorded on the first reading.
pub fn spawn_crash_class(rc int, err string) bool {
	if rc != 139 {
		return false
	}
	return err.contains('os__execve') || err.contains('unix_spawn_process')
}

// regrade_class names WHY a binary case's first reading is re-graded once,
// serially, before it is recorded — or '' when the reading stands as it is.
//
// '' is the answer for every ordinary reading, including a non-zero exit and a
// mismatched output: those are the gate's verdicts and they are not re-taken.
pub fn regrade_class(hung bool, rc int, err string) string {
	if hung {
		return 'HANG'
	}
	if spawn_crash_class(rc, err) {
		return 'SPAWN-CRASH'
	}
	return ''
}

// load_1m_str is the one-minute load average as a bare string, recorded beside
// a HANG or a re-grade so the next row is classifiable from the log alone
// (#1473(b)). An unreadable load answers `unknown` rather than a number nobody
// took: the log has to be able to say "we do not know" without lying.
pub fn load_1m_str() string {
	raw := os.execute('sysctl -n vm.loadavg')
	if raw.exit_code == 0 {
		cleaned := raw.output.replace('{', ' ').replace('}', ' ').trim_space()
		parts := cleaned.split(' ').filter(it != '')
		if parts.len > 0 {
			return parts[0]
		}
	}
	if os.exists('/proc/loadavg') {
		txt := os.read_file('/proc/loadavg') or { '' }
		parts := txt.trim_space().split(' ').filter(it != '')
		if parts.len > 0 {
			return parts[0]
		}
	}
	return 'unknown'
}

// slurp_both drains a child's stdout AND stderr CONCURRENTLY (#1473's root).
//
// THE DEADLOCK IT REMOVES, read off a stack sample the gate now takes before it
// kills a hung case (part (c) of #1473, which is what found this):
//
//     828 main__eval_and_print → builtin__eprintln → __write_nocancel
//
// The child was blocked WRITING TO STDERR. The grader drained stdout to EOF
// first and only then read stderr, so a case whose diagnostic fills the 64 KB
// stderr pipe buffer stops there — and the parent is meanwhile blocked in
// stdout_slurp waiting for a child that can no longer run. Neither moves until
// the 120 s watchdog kills the child, and the gate records "HANG … this is a
// deadlock". It was right about the word and wrong about whose deadlock.
//
// That explains every fact #1473 recorded and the load sensitivity with it:
// the five cases that hung on 2026-09-19 are all callable/fn-emission cases,
// the ones that write a long refusal to stderr, and `program-fn-010` — which
// exits in under a second 25 times out of 25 in isolation — is one of them.
// Load does not cause the deadlock; it changes how much of stdout the parent
// has consumed before the child's stderr buffer fills, which is the coin flip.
//
// The fix is to read both pipes at once. `os.fd_slurp` on the raw descriptor is
// byte-for-byte what `stderr_slurp` does on this platform (process.c.v's
// `_slurp_from` is `fd_slurp(p.stdio_fd[pkind]).join('')`), and taking the fd
// by value means the spawned thread shares no Process state with the caller.
pub fn slurp_both(stdout_fd int, stderr_fd int) (string, string) {
	err_ch := chan string{cap: 1}
	spawn fn (fd int, ch chan string) {
		ch <- os.fd_slurp(fd).join('')
	}(stderr_fd, err_ch)
	out := os.fd_slurp(stdout_fd).join('')
	errs := <-err_ch
	return out, errs
}
