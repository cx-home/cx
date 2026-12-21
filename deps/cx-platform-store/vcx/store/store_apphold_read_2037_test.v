module store

// cx-private#2037 P27X step 1 READ: the appender's three takes of the store
// lock are stepped with nothing unnamed — each take's steps sum to its hold
// (ns, from the take to its release), and the hold (take 3) is stepped once
// an append. Counters only (CX_COLD_STATS); nothing the append does changes.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn aph_append(j cx.Node, stream string, i int, level string) string {
	ev := (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string(level)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn aph_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn test_apphold_takes_are_stepped_with_nothing_unnamed_2037() {
	caps_set_all()
	// W2's landing env: the write-lock pair off (the speculation take is made)
	g_2037_onetake = 2
	g_2037_ulmemo = 2
	root := os.join_path(os.temp_dir(), 'cx_apphold_read_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 200
	j := aph_open(root)
	id0 := jrn_handle_of(j) or { panic('handle') }
	j0 := journal_lookup(id0) or { panic('journal') }
	mut ms0 := store_lookup(j0.store_id) or { panic('store') }
	assert ms0.obj_pack != unsafe { nil }
	ms0.obj_pack.set_active_seal(8)
	for k in 0 .. n {
		assert aph_append(j, 'agg-${k}', 0, 'none') == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	// a reopen: every stream's next append is its first touch
	j2 := aph_open(root)
	was := g_wl_stat
	g_wl_stat = true
	ap_reset()
	for k in 0 .. n {
		assert aph_append(j2, 'agg-${k}', 1, 'full') == ''
	}
	for k in 0 .. n {
		assert aph_append(j2, 'agg-${k}', 2, 'full') == ''
	}
	g_wl_stat = was
	println(store_ap_steps_line(u64(2 * n)))
	for k in 1 .. 4 {
		t := ap_take_read(k)
		println('APHOLD take ${k}: takes ${t.takes} hold-ns ${t.hold_ns} steps-ns ${t.sum_ns}')
		assert t.sum_ns == t.hold_ns, 'take ${k}: its steps (${t.sum_ns} ns) do not sum to its hold (${t.hold_ns} ns)'
	}
	h := ap_take_read(3)
	assert h.takes == u64(2 * n), 'the hold is stepped once an append: ${h.takes} of ${2 * n}'
	assert h.hold_ns > 0
	sp := ap_take_read(2)
	assert sp.takes == u64(2 * n), 'the speculation take is stepped once an append: ${sp.takes}'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
