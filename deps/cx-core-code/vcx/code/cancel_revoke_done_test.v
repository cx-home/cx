module code

import cx

// cancel_revoke_done_test.v — a cancel that reaches a future whose body has
// already finished must revoke no thread (§10.5.7.2, #541). [?with-open] closes
// its handle on scope exit by cancel-and-join, so closing a finished [?async]
// put the finished body's pthread id into the revoked-thread registry after the
// body's own exit had cleared it, and nothing cleared it again: the next body
// that ran on a thread with that id (a [par] worker, a later future) was denied
// every capability. The profile gate read it as program-core176's three [par]
// appends answering q or qq (CXER0271 on the revoked worker) whenever
// program-sap-raii-01-with-open-future graded before it in the same shard.

fn revoked_count() int {
	mut l := unsafe { g_revoked_tids_lock }
	l.rlock()
	defer { l.runlock() }
	return g_revoked_tids.len
}

fn test_closing_a_finished_future_leaves_no_thread_revoked() {
	n0 := revoked_count()
	prog := cx.parse_program('[?with-open [?async [+ 21 21]] \$f [?await \$f]]') or {
		assert false, 'parse failed: ${err}'
		return
	}
	mut env := new_env()
	r := eval(prog.body, mut env) or {
		assert false, 'eval failed: ${err}'
		return
	}
	assert r.str().contains('42'), 'the program answers 42, got ${r.str()}'
	assert revoked_count() == n0, 'closing a finished future left ${revoked_count() - n0} thread(s) in the revoked registry'
}

fn test_cancelling_a_finished_future_revokes_nothing() {
	n0 := revoked_count()
	prog := cx.parse_program('[?let [= \$f [?async [+ 1 2]]] [= \$v [?await \$f]] [= \$c [?cancel \$f]] \$v]') or {
		assert false, 'parse failed: ${err}'
		return
	}
	mut env := new_env()
	_ := eval(prog.body, mut env) or {
		assert false, 'eval failed: ${err}'
		return
	}
	assert revoked_count() == n0, 'cancelling a finished future left ${revoked_count() - n0} thread(s) in the revoked registry'
}
