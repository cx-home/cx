module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

// cx-private#2106 row R2 (a fold of an aggregate against FoundationDB's range read plus a
// client fold): a journal read of a stored entry took the document's TEXT — the object
// graph rebuilt the entry's nodes, rendered them back to canonical text, and the journal
// parsed that text again; the entry's payload the same a second time. Render plus parse
// were ~55 % of a fold's time on box-2 (perf-2106 sample r2a, 12-02). The store already
// answers a local document as its node (store_doc_node, cx-platform-store#43), so a read
// of a reopened journal — whose bounded window holds none of the entries — renders no
// document to text, and answers the same entries with the same events.

fn jrn2106_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn jrn2106_append(j cx.Node, stream string, i int) {
	ev := (cx.parse('[turn i=${i} note="n ${i}" [v "${'x'.repeat(40)}"]]') or { panic('parse') }).elements[0]
	mut kv := [
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
	]
	if stream != '' {
		kv << cx.mk_entry('stream', cx.mk_string(stream))
	}
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(kv)]) or { panic('append ${stream}') }
	assert !is_err_value(r), 'append ${stream}: ${render_canonical(r)}'
}

fn jrn2106_texts(j cx.Node) u64 {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	ms := store_lookup(jj.store_id) or { panic('store') }
	return stdatomic.load_u64(&ms.doc_texts)
}

// jrn2106_events reads `since 1` and answers each entry's seq and its event's i
fn jrn2106_since(j cx.Node, stream string) []string {
	mut args := [j, cx.mk_int(1)]
	if stream != '' {
		args << cx.mk_string(stream)
	}
	r := journal_stdlib_builtin('journal-since', args) or { panic('since') }
	assert !is_err_value(r), 'since ${stream}: ${render_canonical(r)}'
	mut out := []string{}
	for it in r.element().items {
		e := it.element()
		ev := jrn_entry_event(*e)
		assert ev.is_element(), 'entry ${jrn_entry_attr(*e, 'seq')} has no event: ${render_canonical(it)}'
		out << '${jrn_entry_attr(*e, 'seq')}:${render_canonical(ev)}'
	}
	return out
}

fn test_a_reopened_journal_reads_its_entries_without_rendering_a_document_to_text() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_2106_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 20
	j := jrn2106_open(root)
	for i in 1 .. n + 1 {
		jrn2106_append(j, 'agg', i)
		jrn2106_append(j, '', i)
	}
	want_named := jrn2106_since(j, 'agg')
	want_default := jrn2106_since(j, '')
	assert want_named.len == n && want_default.len == n
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }

	j2 := jrn2106_open(root)
	t0 := jrn2106_texts(j2)
	got_named := jrn2106_since(j2, 'agg')
	t1 := jrn2106_texts(j2)
	got_default := jrn2106_since(j2, '')
	t2 := jrn2106_texts(j2)
	assert got_named == want_named, 'named stream read back differs:\n${got_named}\nwant\n${want_named}'
	assert got_default == want_default, 'default stream read back differs:\n${got_default}\nwant\n${want_default}'
	assert want_named[n - 1] == '${n}:[turn i=${n} note=\'n ${n}\' [v ${'x'.repeat(40)}]]', want_named[n - 1]
	// the head and the stream index may still be read as text (a few meta documents);
	// none of the 2 x n entry documents nor their payloads
	assert t1 - t0 < 4, 'a named-stream read of ${n} entries rendered ${t1 - t0} documents to text'
	assert t2 - t1 < 4, 'a default-stream read of ${n} entries rendered ${t2 - t1} documents to text'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
