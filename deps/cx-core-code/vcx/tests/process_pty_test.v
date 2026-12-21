module main

import os
import testenv

// process_pty_test.v — BEHAVIORAL conformance for §3.6 pseudo-terminal:
// spawn-pty allocates a real pty (openpty + posix_spawn), attaches the child's
// stdio to the slave (so the child sees a tty), and the `pty` accessor returns
// one bidirectional io-style master handle (process.md §3.6). TDD red test for
// the pty stub (CXER4009 even where ptys exist); passes once spawn-pty is real.
// Hermetic loopback: a child prints to its (pty) stdout; we read it off the
// master. The round-trip only works over a real pty master fd.

fn cx_binary() string {
	return testenv.cx_bin()
}

fn write_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

fn test_process_spawn_pty_roundtrip() {
	$if windows {
		eprintln('SKIP: ConPTY path not exercised on this runner')
		return
	}
	prog := write_tmp('cx_pty.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$h [\$p:spawn-pty ("sh", "-c", "echo pty-hello")]]\n' +
		'  [?let [= \$m [\$p:pty \$h]]\n' +
		'    [\$io:read-line \$m]]]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	out := res.output
	assert out.contains('pty-hello'), 'spawn-pty did not round-trip child output over a real pty master; got: ${out}'
}

// isatty: a child gating on a tty must see one under spawn-pty (the whole point).
fn test_process_pty_is_a_tty() {
	$if windows {
		eprintln('SKIP: ConPTY path not exercised on this runner')
		return
	}
	prog := write_tmp('cx_pty_isatty.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$h [\$p:spawn-pty ("sh", "-c", "test -t 1 && echo IS_TTY || echo NOT_TTY")]]\n' +
		'  [?let [= \$m [\$p:pty \$h]]\n' +
		'    [\$io:read-line \$m]]]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	out := res.output
	assert out.contains('IS_TTY'), 'child under spawn-pty did not see a tty on stdout; got: ${out}'
}

// lifecycle: wait on a pty child returns its exit code (waitpid on the bare pid).
fn test_process_pty_wait_exit_code() {
	$if windows {
		eprintln('SKIP')
		return
	}
	prog := write_tmp('cx_pty_wait.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?let [= \$h [\$p:spawn-pty ("sh", "-c", "exit 7")]]\n' +
		'  [\$p:wait \$h]]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	out := res.output.trim_space()
	assert out == '7', 'pty child wait did not return the real exit code; got: ${out}'
}

// Regression: stdout/stderr/stdin on a PTY handle must NOT segfault. A pty
// handle has a nil os.Process (native pty); the stream accessors used to deref
// it. They now resolve to the bidirectional master, so reading $p:stdout of a
// pty child works (multiplexed onto the master — the child sees a tty).
fn test_process_pty_stdout_accessor_no_crash() {
	$if windows {
		eprintln('SKIP')
		return
	}
	prog := write_tmp('cx_pty_stdout.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$h [\$p:spawn-pty ("bash", "-c", "test -t 1 && echo TTY || echo PIPE")]]\n' +
		'  [\$io:read-line [\$p:stdout \$h]]]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	assert res.exit_code == 0, 'stdout accessor on a pty handle crashed (exit ${res.exit_code}); out: ${res.output}'
	assert res.output.contains('TTY'), 'pty stdout accessor did not read the master; got: ${res.output}'
}

// #1125 (cx-private) — the suite-storm flake, made deterministic. On macOS the
// pty discarded what a child wrote once the child's exit completed, about half
// a second after the write, when the parent had not read it yet; under the -j12
// storm the parent read late and saw ''. These two cases read late ON PURPOSE
// (a one-second pause, and a reap before the read), so they red on every run
// without the fix rather than one run in many — and the read must still reach
// EOF once the child is gone (§3.6), which read-all proves by returning.
fn test_process_pty_late_reader_keeps_child_output() {
	$if windows {
		eprintln('SKIP')
		return
	}
	prog := write_tmp('cx_pty_late.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$h [\$p:spawn-pty ("sh", "-c", "echo pty-late")]]\n' +
		'  [?let [= \$m [\$p:pty \$h]]\n' +
		'        [= \$pause [\$p:run ("sleep", "1")]]\n' +
		'    [\$io:read-line \$m]]]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	assert res.output.contains('pty-late'), 'a reader one second late lost the pty child output; got: ${res.output}'
}

fn test_process_pty_reaped_child_output_then_eof() {
	$if windows {
		eprintln('SKIP')
		return
	}
	prog := write_tmp('cx_pty_reaped.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$h [\$p:spawn-pty ("sh", "-c", "echo pty-reaped")]]\n' +
		'  [?let [= \$m [\$p:pty \$h]] [= \$w [\$p:wait \$h]]\n' +
		'    [\$io:read-all \$m]]]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	assert res.exit_code == 0, 'read-all on the master of a reaped pty child did not reach EOF (exit ${res.exit_code}); out: ${res.output}'
	assert res.output.contains('pty-reaped'), 'the output of a reaped pty child was lost; got: ${res.output}'
}


// REFUTE-1 (batch H4) p05b: the parent closes its pty handle, the child writes
// again, the parent waits. The pump's write into the closed pipe must not
// signal the parent (SIGPIPE killed it, exit 141, on macOS); wait answers the
// child's exit code.
fn test_process_pty_closed_handle_then_child_writes() {
	$if windows {
		eprintln('SKIP')
		return
	}
	prog := write_tmp('cx_pty_closed_reader.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?lib \'cx-stdlib/strings\' as=s]\n' +
		'[?let [= \$h [\$p:spawn-pty ("sh", "-c", "echo hi; sleep 0.2; echo more")]] [= \$m [\$p:pty \$h]]\n' +
		'  [= \$l [\$io:read-line \$m]] [= \$c [\$io:close \$m]] [= \$w [\$p:wait \$h]]\n' +
		'  ([\$s:trim \$l], \$w)]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	assert res.exit_code == 0 && res.output.contains('(hi, 0)'), 'closing the pty handle before the child wrote again killed the parent or lost the exit code (exit ${res.exit_code}); out: ${res.output}'
}

// REFUTE-1 (batch H4) p04: after $process:close the pty handle is closed with
// the process's stdio (§3.2 close); a write through it is refused, never a
// write to whatever file reused the master's descriptor number.
fn test_process_pty_write_after_close_is_refused() {
	$if windows {
		eprintln('SKIP')
		return
	}
	f1 := os.join_path(os.temp_dir(), 'cx_pty_after_close_f1.txt')
	os.rm(f1) or {}
	prog := write_tmp('cx_pty_after_close.cx', '[?lib \'cx-stdlib/process\' as=p]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$h [\$p:spawn-pty ("cat")]] [= \$m [\$p:pty \$h]] [= \$c [\$p:close \$h]]\n' +
		'  [= \$f [\$io:open "${f1}" "w"]]\n' +
		'  [= \$wr [\$io:write-string \$m "LEAKED-INTO-AN-UNRELATED-FILE"]]\n' +
		'  [= \$x [\$io:close \$f]]\n' +
		'  (\$wr, [\$io:read-file "${f1}"])]\n')
	res := os.execute('${cx_binary()} --allow-all ${prog}')
	content := os.read_file(f1) or { '' }
	assert !content.contains('LEAKED'), 'a write to a closed pty handle landed in an unrelated file; out: ${res.output}'
	assert res.output.contains('CXER'), 'a write to a closed pty handle was not refused; out: ${res.output}'
}
