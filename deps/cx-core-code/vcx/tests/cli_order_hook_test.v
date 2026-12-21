// cli_order_hook_test.v — cx-private#2063: the cli.order training hook
// (scripts/cli_order/order_cov.c) never blocks a thread on a lock another,
// suspended, thread holds.
//
// make cli-order's coverage cli hung with both streams empty (box-2 13:52 and
// 19:08 ET 11-18, 30 min each). box-p-h2063's stacks named it: one thread was
// stopped inside the hook's fprintf holding the stdio FILE lock, the other
// threads — a GC mark worker among them — waited in flockfile at their next
// first entry, and the collector's stop-the-world never finished. The hook
// runs at the first entry of every function on every thread, the collector's
// own threads included, so it may take no lock at all.
//
// The harness (testdata/cli_order/hook_suspend.c) is built with the same
// coverage flags and linked with the hook as make cli-order builds the cli: a
// worker enters fresh functions while the main thread suspends it with
// thread_suspend (as the collector does on macOS) and enters a fresh function
// of its own, 200 times. A locking hook hangs it (alarm: SIGALRM); the run
// also writes every first entry, 20,200 lines.
module main

import os
import testenv

fn test_cov_hook_takes_no_lock_a_suspended_thread_holds() {
	$if !macos {
		println('skip: the hook and thread_suspend are Mach-O / Mach')
		return
	}
	vcx := os.dir(os.dir(testenv.cx_bin()))
	hook := os.join_path(os.dir(vcx), 'scripts', 'cli_order', 'order_cov.c')
	harness := os.join_path(vcx, 'tests', 'testdata', 'cli_order', 'hook_suspend.c')
	assert os.exists(hook), 'no ${hook}'
	dir := os.join_path(os.temp_dir(), 'cx_cov_hook_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	obj := os.join_path(dir, 'order_cov.o')
	bin := os.join_path(dir, 'hook_suspend')
	out := os.join_path(dir, 'first-entries.txt')
	// the hook as make cli-order compiles it: -O2, without coverage
	c := os.execute('cc -O2 -c ${os.quoted_path(hook)} -o ${os.quoted_path(obj)} 2>&1')
	assert c.exit_code == 0, c.output
	l := os.execute('cc -O0 -fsanitize-coverage=func,trace-pc-guard ${os.quoted_path(harness)} ${os.quoted_path(obj)} -o ${os.quoted_path(bin)} 2>&1')
	assert l.exit_code == 0, l.output
	r := os.execute('CX_ORDER_OUT=${os.quoted_path(out)} ${os.quoted_path(bin)} 2>&1')
	assert r.exit_code == 0, 'the harness did not finish (exit ${r.exit_code}; 142 = SIGALRM after 60 s): a thread entering a function for the first time blocked on a lock the suspended thread held inside the hook — the make cli-order hang (cx-private#2063). ${r.output}'
	lines := os.read_lines(out) or { panic(err) }
	assert lines.len == 20200, 'the hook wrote ${lines.len} first entries, not the harness\'s 20,200'
}
