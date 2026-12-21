module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// cx-private#2037 row W2 (sustained writes, 10 M aggregates loaded): a
// file:// reopen loaded EVERY named stream before the open answered — the
// tenant's head aliases listed whole (one list element a stream) and each
// stream's head entry read and parsed into the handle. Opening a store of
// 1,000,000 one-entry aggregates peaked at 1.38 GB with no write at all
// (200,000: 351 MB), about 1.2x the store's size on disk, and the W2 cx arm
// at 10 M peaked at 12.5 GB against RocksDB's 282 MB. A reopen now loads a
// named stream on its first touch; a read that walks every stream (the
// stream list, coherence, snapshots) loads them all first, in the order the
// eager reopen had them (journal.md §2.1.1).

fn jln_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn jln_append(j cx.Node, stream string, i int) {
	ev := (cx.parse('[turn i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${stream}') }
	assert !is_err_value(r), 'append ${stream}: ${render_canonical(r)}'
}

fn jln_loaded(j cx.Node) int {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return jj.named.len
}

fn jln_head_seq(j cx.Node, stream string) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { panic('head') }
	if !h.is_element() {
		return render_canonical(h)
	}
	return jrn_entry_attr(h.element(), 'seq')
}

fn jln_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn test_a_reopen_loads_no_named_stream_until_one_is_touched_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lazy_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jln_open(root)
	n := 200
	for k in 0 .. n {
		jln_append(j, 'agg-${k}', 0)
	}
	jln_append(j, 'agg-9', 1)
	jln_close(j)
	j2 := jln_open(root)
	assert jln_loaded(j2) == 0, 'a reopen loaded ${jln_loaded(j2)} of ${n} named streams before any was touched'
	// a read of one stream loads that stream alone, at its durable head
	assert jln_head_seq(j2, 'agg-5') == '1'
	assert jln_loaded(j2) == 1
	// an append continues the stream's chain from its durable head
	jln_append(j2, 'agg-9', 2)
	assert jln_head_seq(j2, 'agg-9') == '3'
	assert jln_loaded(j2) == 2
	jln_close(j2)
	j3 := jln_open(root)
	assert jln_head_seq(j3, 'agg-9') == '3'
	jln_close(j3)
}

fn test_a_walk_of_every_stream_after_a_lazy_reopen_sees_them_all_in_order_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lazy_all_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jln_open(root)
	for s in ['zeta', 'alpha', 'mid'] {
		jln_append(j, s, 0)
	}
	jln_append(j, 'mid', 1)
	sid := jln_store_id(j)
	// the index as a store written before holds it: every stream, first-append order
	assert jrn_write_stream_index(sid, 't', ['zeta', 'alpha', 'mid']) == none
	jln_close(j)
	j2 := jln_open(root)
	// touch one stream first: the walk lists the :all order (by name), not the touch order
	// (cx-platform-store#147: `streams` answers one order whatever was read before)
	assert jln_head_seq(j2, 'mid') == '2'
	assert jln_streams(j2) == ['alpha', 'mid', 'zeta']
	assert jln_loaded(j2) == 3
	// the walked stream keeps the state the touch loaded (its head)
	assert jln_head_seq(j2, 'mid') == '2'
	jln_append(j2, 'mid', 2)
	assert jln_head_seq(j2, 'mid') == '3'
	jln_close(j2)
}

fn test_a_stream_no_store_holds_stays_unknown_after_a_lazy_reopen_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lazy_none_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jln_open(root)
	jln_append(j, 'only', 0)
	jln_close(j)
	j2 := jln_open(root)
	h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('never')]) or { panic('head') }
	assert !h.is_element() || jrn_entry_attr(h.element(), 'seq') in ['', '0'], 'an unknown stream answered a head: ${render_canonical(h)}'
	jln_append(j2, 'never', 0)
	assert jln_head_seq(j2, 'never') == '1'
	assert jln_head_seq(j2, 'only') == '1'
	jln_close(j2)
}

fn jln_store_id(j cx.Node) int {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return jj.store_id
}

fn jln_streams(j cx.Node) []string {
	r := journal_stdlib_builtin('journal-streams', [j]) or { return []string{} }
	mut out := []string{}
	if r.is_element() {
		for it in r.element().items {
			if it.is_string() {
				out << it.string_value()
			}
		}
	}
	return out
}

// A stream's head that faults on its first touch after a lazy reopen is not a
// stream the store holds no head of: the eager reopen failed the open on that
// fault, and taking it as absence started the stream over at genesis, so the
// next append wrote seq 1 over the stream's chain. The append answers the
// fault, and the handle keeps no state for the stream until a read succeeds.
fn test_a_head_read_fault_on_first_touch_is_not_a_new_stream_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lazy_fault_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jln_open(root)
	for i in 0 .. 3 {
		jln_append(j, 'acct', i)
	}
	jln_append(j, 'other', 0)
	jln_close(j)
	j2 := jln_open(root)
	mut ms := store_lookup(jln_store_id(j2)) or { panic('store') }
	ms.is_open = false
	ev := (cx.parse('[turn i="9"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string('acct')),
	])
	r := journal_stdlib_builtin('journal-append', [j2, ev, at]) or { cx.mk_string('none') }
	ms.is_open = true
	assert is_err_value(r), 'an append whose head read faulted answered ${render_canonical(r)}'
	assert jln_loaded(j2) == 0, 'a faulted first touch left ${jln_loaded(j2)} stream state(s) in the handle'
	jln_append(j2, 'acct', 3)
	assert jln_head_seq(j2, 'acct') == '4', 'the append after the fault restarted the chain'
	jln_close(j2)
	j3 := jln_open(root)
	assert jln_head_seq(j3, 'acct') == '4'
	jln_close(j3)
}
