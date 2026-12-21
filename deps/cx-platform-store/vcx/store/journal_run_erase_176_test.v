module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#176 S3 (RULING DECIDE-1 01:47 ET 12-10 (2)): deleting a payload by its
// address erases it whether it is stored as a document or in a run; the entry and the chain
// are unchanged and verify's payload axis reports it erased. The corpus cases are
// conformance/platform/journal.cxd journal-116, journal-121 and journal-132 (red with the lane
// on: delete-doc answered `deleted false` and the payload stayed).

fn je_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn je_append(j cx.Node, i int) string {
	ev := (cx.parse('[fact n=${i} k="v${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r) && r.is_element(), 'append ${i}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn je_store(j cx.Node) cx.Node {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return jrn_store_handle(jj.store_id)
}

fn je_delete(j cx.Node, addr string) string {
	r := store_stdlib_builtin('store-delete-doc', [je_store(j), cx.mk_string(addr)]) or {
		panic('delete')
	}
	return render_canonical(r)
}

fn je_read(j cx.Node, seq int) cx.Element {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq))]) or { panic('read') }
	assert r.is_element(), 'read ${seq}: ${render_canonical(r)}'
	return *r.element()
}

fn je_verify(j cx.Node) cx.Element {
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or { panic('verify') }
	assert r.is_element(), 'verify: ${render_canonical(r)}'
	return *r.element()
}

fn je_laned(j cx.Node, seq int) bool {
	jj, _, _ := jrn_get_open(j)
	_ := jrun_frame_of(jj.store_id, 'acme', '', seq) or { return false }
	return true
}

// journal-116 / -132's shape on mem://: the laned payload deletes by its address
fn test_delete_doc_erases_a_laned_payload() {
	defer {
		g_jrn_run_lane = false
	}
	j := je_open('mem://je176-a')
	a1 := je_append(j, 1)
	je_append(j, 2)
	assert je_laned(j, 1), 'the lane holds seq 1 (the case is about a laned payload)'
	v0 := je_verify(j)
	assert jrn_entry_attr(v0, 'valid') == 'true'
	head := jrn_entry_attr(v0, 'head-hash')
	assert je_delete(j, a1) == 'true', 'delete-doc of a laned payload by its address'
	// the payload is gone from every read; the sibling stays
	assert !jrn_entry_event(je_read(j, 1)).is_element(), 'seq 1 reads event-less after the erase'
	assert jrn_entry_event(je_read(j, 2)).is_element(), 'seq 2 still hydrates'
	g := store_stdlib_builtin('store-get-doc-text', [je_store(j), cx.mk_string(a1)]) or {
		cx.mk_null()
	}
	assert !g.is_string(), 'the erased payload reads by its address: ${render_canonical(g)}'
	// the chain is unchanged and verify's payload axis counts the erasure (journal-132)
	v := je_verify(j)
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(v, 'head-hash') == head
	assert jrn_entry_attr(v, 'unattributed-missing') == '1', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(v, 'payloads-verified') == '1'
	// a second delete answers false, as for a document; an unknown address too
	assert je_delete(j, a1) == 'false'
	assert je_delete(j, 'sha2-256:' + '0'.repeat(64)) == 'false'
}

// file://: a payload in a sealed run and one in the active log; the erasure holds across a
// close and a reopen
fn test_delete_doc_erases_sealed_and_active_payloads_across_reopen() {
	root := os.join_path(os.temp_dir(), 'cx_je176_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 4 * 1024
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := je_open(url)
	mut addrs := []string{}
	for i in 1 .. 121 {
		addrs << je_append(j, i)
	}
	assert je_laned(j, 3) && je_laned(j, 119)
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	cat := jrun_catalog(mut ms) or { panic(err) }
	assert cat.len > 0 && cat[0].first_seq <= 3 && cat.last().first_seq + cat.last().count - 1 < 119, 'seq 3 in a sealed run, seq 119 in the active log: ${cat.len} runs sealed'
	head := jrn_entry_attr(je_verify(j), 'head-hash')
	assert je_delete(j, addrs[2]) == 'true', 'seq 3 (a sealed run)'
	assert je_delete(j, addrs[118]) == 'true', 'seq 119 (the active log)'
	assert !jrn_entry_event(je_read(j, 3)).is_element()
	assert !jrn_entry_event(je_read(j, 119)).is_element()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	j2 := je_open(url)
	assert !jrn_entry_event(je_read(j2, 3)).is_element(), 'seq 3 stays erased after the reopen'
	assert !jrn_entry_event(je_read(j2, 119)).is_element(), 'seq 119 stays erased after the reopen'
	assert jrn_entry_event(je_read(j2, 4)).is_element()
	v := je_verify(j2)
	assert jrn_entry_attr(v, 'valid') == 'true', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert jrn_entry_attr(v, 'head-hash') == head
	assert jrn_entry_attr(v, 'unattributed-missing') == '2', 'verify: ${render_canonical(cx.mk_element(v))}'
	assert je_delete(j2, addrs[2]) == 'false'
	// a third erasure after the reopen keeps the first two
	assert je_delete(j2, addrs[59]) == 'true'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	j3 := je_open(url)
	for s in [3, 60, 119] {
		assert !jrn_entry_event(je_read(j3, s)).is_element(), 'seq ${s} erased after the second reopen'
	}
	assert jrn_entry_attr(je_verify(j3), 'unattributed-missing') == '3'
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_null() }
}

// design-store151n JUDGED S3 change 1: a failed list write leaves the payload not erased
// (in this process, for a second delete, and after a reopen)
fn test_a_failed_erased_list_write_leaves_the_payload_whole() {
	root := os.join_path(os.temp_dir(), 'cx_je176w_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrun_erase_write_fail = false
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := je_open(url)
	a1 := je_append(j, 1)
	je_append(j, 2)
	g_jrun_erase_write_fail = true
	d := je_delete(j, a1)
	g_jrun_erase_write_fail = false
	assert d != 'true' && d != 'false', 'a failed write raises: ${d}'
	assert jrn_entry_event(je_read(j, 1)).is_element(), 'the payload still reads after the failed erase'
	assert je_delete(j, a1) == 'true', 'a second delete erases it'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	j2 := je_open(url)
	assert !jrn_entry_event(je_read(j2, 1)).is_element()
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
}

// design-store151n JUDGED S3 change 2: an erased list that cannot be read fails the load —
// the journal does not open with the erased payloads back
fn test_an_unreadable_erased_list_refuses_the_open() {
	root := os.join_path(os.temp_dir(), 'cx_je176u_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := je_open(url)
	a1 := je_append(j, 1)
	je_append(j, 2)
	assert je_delete(j, a1) == 'true'
	// the list document goes; its alias stays
	jj, _, _ := jrn_get_open(j)
	lh := jrn_store_get_alias(jj.store_id, jrun_erased_alias) or { panic('no list alias') }
	r := store_stdlib_builtin('store-delete-doc', [je_store(j), cx.mk_string(lh)]) or {
		panic('delete list')
	}
	assert render_canonical(r) == 'true'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	// a fresh directory load, as a new process's open makes
	jrn_run_dir_drop(jj.store_id)
	caps_set_all()
	g_jrn_run_lane = true
	j2 := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		cx.mk_null()
	}
	t := render_canonical(j2)
	assert is_err_value(j2) && t.contains('erased list'), 'the open refuses: ${t}'
}
