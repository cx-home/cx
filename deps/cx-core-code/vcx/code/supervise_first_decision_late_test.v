module code

import os
import time

// supervise_first_decision_late_test.v — cx-core-code#292: under load,
// conformance/stdlib/supervise.cxd's restart cases (sup-001, sup-002, sup-003,
// sup-008, sup-009, sup-012 in the gate's in-process lane) got only the first
// child-exited event. The supervisor's first restart decision published its
// child-restarted / child-started events after the case's one batch receive,
// [?receive from=$ev max=N deadline=8000], had expired: the receive is right
// (it polls until it holds N messages or the deadline passes, code.md
// §10.4.3a — no early return), and the events were not lost (sup-011's next
// receive read them), so the case's own wait assumed the decision lands
// within 8 s of the exit. This test forces that delay: the supervisor's first
// child-restarted send sleeps 9 s before it publishes, and each case's own
// program, read from the corpus as the gate reads it, must still answer its
// expected text.

const late_pause_ms = 9000

fn late_case(id string) (string, string) {
	src := os.read_file(os.join_path(@VMODROOT, '..', 'conformance', 'stdlib', 'supervise.cxd')) or {
		panic(err)
	}
	at := src.index('[case id=${id} ') or { panic('no case ${id} in supervise.cxd') }
	rest := src[at..]
	prog := rest.all_after('[in-code [#\n').all_before('\n#]]')
	want := rest.all_after('[out-text [#\n').all_before('\n#]]')
	return prog, want
}

fn late_run(id string) {
	prog, want := late_case(id)
	g_send_test_pause_head = 'child-restarted'
	g_send_test_pause_ms = late_pause_ms
	g_send_test_pause_left = 1
	defer {
		g_send_test_pause_ms = 0
		g_send_test_pause_left = 0
	}
	sw := time.new_stopwatch()
	out := eval_code('', prog, 'text') or {
		assert false, '${id}: eval failed: ${err}'
		return
	}
	ms := sw.elapsed().milliseconds()
	assert g_send_test_pause_left == 0, '${id}: the forced delay never ran (no child-restarted was sent)'
	assert ms >= late_pause_ms, '${id}: ran ${ms} ms, under the ${late_pause_ms} ms forced delay'
	assert out.trim_space() == want.trim_space(), '${id}: the first restart decision published ${late_pause_ms} ms late, and the case answered\n  got:      ${out.trim_space()}\n  expected: ${want.trim_space()}'
}

fn test_sup001_one_for_one_answers_when_the_first_restart_is_late() {
	late_run('sup-001-permanent-panic-restart-sequence')
}

fn test_sup008_one_for_all_answers_when_the_first_restart_is_late() {
	late_run('sup-008-one-for-all-cancel-reverse-restart-in-order')
}
