// vtest retry: 0
module fabric

// https://github.com/cx-home/cx-platform-store/issues/220: an append whose commit write failed
// answers the store's CXER1116 with held=true — the entry is in the open journal and is written
// with the next commit. The §9.1 dead letter appended by fab_policy_gate is then in: the group's
// offset moves past the entry, and the next delivery pass appends no second one (red: the gate
// answered the error, the entry stayed the head, and the next pass dead-lettered it again).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import store

fn dlh_call(name string, args []cx.Node) cx.Node {
	r := store.journal_stdlib_builtin(name, args) or { panic(name) }
	assert !is_err_value(r), '${name}: ${render_canonical(r)}'
	return r
}

fn test_a_dead_letter_the_journal_holds_is_not_appended_twice_220() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_dlh220_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	je := dlh_call('journal-open', [cx.mk_string(url), cx.mk_string('acme'), cx.mk_map([])])
	ev := (cx.parse('[order [id "o-1"]]') or { panic('parse') }).elements[0]
	en := dlh_call('journal-append', [je, ev,
		cx.mk_map([cx.mk_entry('actor', cx.mk_string('a')),
			cx.mk_entry('authority', cx.mk_string('b')),
			cx.mk_entry('stream', cx.mk_string('orders'))])])
	j, _, ok := store.jrn_get_open(je)
	assert ok
	// the one delivery the policy allows
	d1, _, ok1 := fab_policy_gate(j, je, 'orders', 'g1', 1, *en.element(), 1, 'orders.dlq')
	assert d1 && ok1
	// the second is past it: the dead letter's commit write fails
	cxstore.fail_next_log_write()
	d2, e2, ok2 := fab_policy_gate(j, je, 'orders', 'g1', 1, *en.element(), 1, 'orders.dlq')
	eprintln('DLH220 the pass whose write failed: deliver=${d2} ok=${ok2} ${render_canonical(e2).replace(root,
		'<root>')}')
	if !ok2 {
		// the entry is still the group's head: the next pass meets it again
		fab_policy_gate(j, je, 'orders', 'g1', 1, *en.element(), 1, 'orders.dlq')
	}
	h := dlh_call('journal-head', [je, cx.mk_string('orders.dlq')])
	assert h.is_element() && h.element().attr('seq') == '1', 'the DLQ stream holds a second dead letter: ${render_canonical(h)}'
	assert !d2 && ok2, 'the held dead letter read as a failure'
	dlh_call('journal-close', [je])
	// and it is in the log
	k := dlh_call('journal-open', [cx.mk_string(url), cx.mk_string('acme'), cx.mk_map([])])
	h2 := dlh_call('journal-head', [k, cx.mk_string('orders.dlq')])
	assert render_canonical(h2).contains('[dead-letter'), 'the reopened DLQ stream: ${render_canonical(h2)}'
	dlh_call('journal-close', [k])
}
