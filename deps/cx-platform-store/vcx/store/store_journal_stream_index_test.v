module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync

// cx-private#784 row P1 (journal appends against the number of streams): a
// stream's genesis must not rewrite a document that lists every stream of
// the tenant. The persisted stream index was one document, read whole,
// searched and written whole again at each new stream's first append — so
// the n-th stream's genesis cost O(n) time and stored O(n) bytes, O(n^2) over
// a preload (#784 P1: 10,000 streams 4 min, 100,000 streams > 21 min of a
// preload at three cores and still running). A file:// reopen still finds
// every named stream with its head: from each stream's own head alias,
// beside the index a store written before still holds (journal.md §2.1.1).

fn jsi_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn jsi_append(j cx.Node, stream string, i int) {
	ev := (cx.parse('[turn i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${stream}') }
	assert !is_err_value(r), 'append ${stream}: ${render_canonical(r)}'
}

fn jsi_streams(j cx.Node) []string {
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

fn jsi_store_id(j cx.Node) int {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return jj.store_id
}

fn test_a_new_stream_rewrites_no_list_of_every_stream_and_a_reopen_finds_them_all() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_sidx_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jsi_open(root)
	n := 300
	for k in 0 .. n {
		jsi_append(j, 'agg-${k}', 0)
	}
	jsi_append(j, 'agg-7', 1)
	// no document of the store lists the tenant's streams: each stream's
	// genesis wrote its own head alias, nothing that grows with the others
	sid := jsi_store_id(j)
	_, found, _ := jrn_get_meta_doc_err(sid, jrn_streams_index_alias('t'))
	assert !found, 'a genesis wrote the whole stream list (${jrn_streams_index_alias('t')})'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := jsi_open(root)
	got := jsi_streams(j2)
	assert got.len == n, 'a reopen found ${got.len} of ${n} streams'
	for k in 0 .. n {
		assert 'agg-${k}' in got, 'a reopen lost agg-${k}'
	}
	h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('agg-7')]) or { panic('head') }
	assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == '2', 'agg-7 head after a reopen: ${render_canonical(h)}'
	jsi_append(j2, 'agg-7', 2)
	jsi_append(j2, 'agg-new', 0)
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j3 := jsi_open(root)
	assert jsi_streams(j3).len == n + 1
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// a store written before still names its streams in the index document:
// a reopen reads it and finds every stream; `streams` lists them in the :all
// order, by name, as it does every journal (cx-platform-store#147)
fn test_a_store_with_the_old_stream_index_still_reopens_every_stream() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_sidx_old_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := jsi_open(root)
	for s in ['zeta', 'alpha', 'mid'] {
		jsi_append(j, s, 0)
	}
	sid := jsi_store_id(j)
	// the index as a store written before holds it: every stream, first-append order
	assert jrn_write_stream_index(sid, 't', ['zeta', 'alpha', 'mid']) == none
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := jsi_open(root)
	assert jsi_streams(j2) == ['alpha', 'mid', 'zeta']
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// a remote journal's reopen asks the daemon for the tenant's stream heads by
// their prefix, and the daemon answers only those: an `aliases` read with
// all=true and no prefix answers every alias of the store — five a journal
// entry, 500,015 at 100,000 entries, encoded under the daemon's one lock past
// the 5 s handshake budget, so a group-move's attach found `no M2` (#784 M2
// at 100,000 on store ceff68e, 3 of 3; xsp_store_profile.md §3 `aliases`)
fn test_a_served_alias_read_by_prefix_answers_only_that_prefix() {
	caps_set_all()
	h := store_open_impl('mem://jsi-wire-${os.getpid()}', '', '', false, true, map[string]string{})
	target := store_stdlib_builtin_inner('store-put-doc-text', [h, cx.mk_string('[d]')]) or { panic('put') }
	for name in ['cx-journal/head/t/s/agg-1', 'cx-journal/head/t/s/agg-2', 'cx-journal/head/t',
		'cx-journal/e/t/1', 'cx-journal/e/t/2', 'latest'] {
		store_stdlib_builtin_inner('store-set-alias', [h, cx.mk_string(name), target]) or { panic('alias') }
	}
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		ctx: ServeContext{
			mounts: {
				'main': h
			}
		}
	}
	srv.next_conn++
	srv.conns[srv.next_conn] = &SxConn{
		id:          srv.next_conn
		out:         chan &SxOutFrame{cap: 16}
		open:        true
		established: true
		mount:       'main'
	}
	mut c := srv.conns[srv.next_conn] or { panic('conn') }
	req := (cx.parse('[aliases all="true" prefix="cx-journal/head/t/s/"]') or { panic('req') }).elements[0].element()
	sx_dispatch_verb_locked(mut srv, mut c, 1, req)
	mut b := []u8{}
	assert sx_out_try_pop(c, mut b), 'no answer'
	got := b.bytestr()
	assert got.contains('cx-journal/head/t/s/agg-1') && got.contains('cx-journal/head/t/s/agg-2'), got
	assert got.count(' [a ') == 2, 'a prefix read answered aliases outside its prefix: ${got}'
}
