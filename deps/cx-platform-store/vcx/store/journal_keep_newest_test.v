module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

// journal.md §3.2 "A stream that keeps only its newest entry" and §4.5's one
// exception (cx-home/cx-platform-fabric#5, decision 58 (a)): a named stream
// created with `keep: "newest"` keeps only its newest entry. Each later append
// drops the entry before it — its pointer, its entry doc, and its payload doc
// unless another entry of the store holds that payload — in the same store
// batch; seq keeps counting, prev-hash still names the dropped entry, reads
// answer the kept entry, verify checks it alone, and the kind survives a
// reattach. The refusals are CXER4610 before anything is written.

fn kn_attr(stream string, keep string) cx.Node {
	return kn_attr_at(stream, keep, -1)
}

fn kn_attr_at(stream string, keep string, expect int) cx.Node {
	mut es := [cx.mk_entry('actor', cx.mk_string('did:key:node-1')),
		cx.mk_entry('authority', cx.mk_string('test:suite'))]
	if stream != '' {
		es << cx.mk_entry('stream', cx.mk_string(stream))
	}
	if keep != '' {
		es << cx.mk_entry('keep', cx.mk_string(keep))
	}
	if expect >= 0 {
		es << cx.mk_entry('expect-pos', cx.mk_int(expect))
	}
	return cx.mk_map(es)
}

fn kn_ev(s string) cx.Node {
	return (cx.parse(s) or { panic('parse ${s}') }).elements[0]
}

fn kn_append(j cx.Node, stream string, keep string, ev string) cx.Node {
	return journal_stdlib_builtin('journal-append', [j, kn_ev(ev), kn_attr(stream, keep)]) or {
		panic('append: ${err.msg()}')
	}
}

fn kn_entry(n cx.Node) cx.Element {
	assert n.is_element() && n.element().name == 'entry', 'an entry: ${render_canonical(n)}'
	return *n.element()
}

fn kn_code(n cx.Node) string {
	r := render_canonical(n)
	return if r.contains('CXER4610') { 'CXER4610' } else { r }
}

// the entries `since 1` answers on `stream`
fn kn_since(j cx.Node, stream string) []cx.Element {
	r := journal_stdlib_builtin('journal-since', [j, cx.mk_int(1), cx.mk_string(stream)]) or {
		panic('since')
	}
	assert !is_err_value(r), 'since: ${render_canonical(r)}'
	mut out := []cx.Element{}
	if r.is_element() && r.element().name == 'entry' {
		out << *r.element()
		return out
	}
	if r.is_element() {
		for it in r.element().items {
			out << kn_entry(it)
		}
	}
	return out
}

fn kn_valid(j cx.Node, stream string) bool {
	v := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([cx.mk_entry('stream', cx.mk_string(stream))])]) or {
		panic('verify')
	}
	return v.is_element() && jrn_entry_attr(v.element(), 'valid') == 'true'
}

fn kn_store_id(j cx.Node) int {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return jj.store_id
}

fn kn_has_doc(j cx.Node, addr string) bool {
	ms := store_lookup(kn_store_id(j)) or { panic('store') }
	return store_doc_present(ms, addr)
}

fn kn_open(url string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open')
	}
}

fn test_a_stream_created_to_keep_its_newest_entry_keeps_only_it() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_keep_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}'
	j := kn_open(url)
	mut prev := cx.Element{}
	mut prev_doc := ''
	for i in 1 .. 6 {
		keep := if i == 1 || i == 3 { 'newest' } else { '' } // only the first append chooses; repeating it is not a change
		e := kn_entry(kn_append(j, 'tenure', keep, '[tenure node=1 epoch=1 offset=${i}]'))
		assert jrn_entry_attr(e, 'seq') == '${i}', 'seq keeps counting: ${render_canonical(cx.mk_element(e))}'
		if i > 1 {
			assert jrn_entry_attr(e, 'prev-hash') == jrn_entry_attr(prev, 'hash'), 'prev-hash names the dropped entry'
			old := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i - 1), cx.mk_string('tenure')]) or {
				panic('read')
			}
			assert !old.is_element() || old.element().name != 'entry', 'seq ${i - 1} is dropped: ${render_canonical(old)}'
			sid := kn_store_id(j)
			if _ := jrn_store_get_alias(sid, jrn_entry_alias_s('acme', 'tenure', i - 1)) {
				assert false, 'its pointer is gone'
			}
			ms := store_lookup(sid) or { panic('store') }
			assert !store_doc_present(ms, prev_doc), 'its entry doc is gone'
		}
		got := kn_since(j, 'tenure')
		assert got.len == 1 && jrn_entry_attr(got[0], 'seq') == '${i}', 'since 1 answers the kept entry only (${got.len})'
		assert kn_valid(j, 'tenure'), 'verify checks the kept entry'
		prev = e
		prev_doc = jrn_store_get_alias(kn_store_id(j), jrn_entry_alias_s('acme', 'tenure', i)) or { '' }
		assert prev_doc != ''
	}
	head := journal_stdlib_builtin('journal-head', [j, cx.mk_string('tenure')]) or { panic('head') }
	assert jrn_entry_attr(kn_entry(head), 'seq') == '5'
	// a plain stream beside it keeps every entry
	for i in 1 .. 4 {
		kn_append(j, 'events', '', '[ev i=${i}]')
	}
	assert kn_since(j, 'events').len == 3
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	// the kind is the stream's: after a reattach the next append drops seq 5
	j2 := kn_open(url)
	got2 := kn_since(j2, 'tenure')
	assert got2.len == 1 && jrn_entry_attr(got2[0], 'seq') == '5', 'after a reattach since 1 answers seq 5 only'
	assert kn_valid(j2, 'tenure')
	e6 := kn_entry(kn_append(j2, 'tenure', '', '[tenure node=2 epoch=6 offset=5]'))
	assert jrn_entry_attr(e6, 'seq') == '6'
	got3 := kn_since(j2, 'tenure')
	assert got3.len == 1 && jrn_entry_attr(got3[0], 'seq') == '6'
	assert kn_since(j2, 'events').len == 3
	// expect-pos is checked against the head as for any stream
	stale := kn_attr_at('tenure', '', 5)
	r := journal_stdlib_builtin('journal-append', [j2, kn_ev('[tenure node=1 epoch=1 offset=9]'), stale]) or {
		panic('append')
	}
	assert render_canonical(r).contains('CXER1114'), 'a stale expect-pos conflicts: ${render_canonical(r)}'
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn test_a_bounded_streams_payload_rides_in_its_entry_and_goes_with_it() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_keep_pay_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := kn_open('file://${root}')
	// the payload rides inside the entry doc: no payload doc of its own
	a := kn_entry(kn_append(j, 'tn', 'newest', '[only-here n=1]'))
	pa := jrn_entry_attr(a, 'payload')
	assert pa != '' && !kn_has_doc(j, pa), 'no separate payload doc for a bounded stream'
	got := kn_since(j, 'tn')
	assert got.len == 1 && render_canonical(jrn_entry_event(got[0])).contains('only-here'), 'the event reads back: ${render_canonical(cx.mk_element(got[0]))}'
	// the same event on a plain stream gets the same address, as its own doc
	p := kn_entry(kn_append(j, 'plain', '', '[only-here n=1]'))
	assert jrn_entry_attr(p, 'payload') == pa, 'the address is the one a payload doc has'
	assert kn_has_doc(j, pa)
	// the bounded stream moves on: its entry, and the payload inside it, go;
	// the plain stream's payload doc stays and reads back
	kn_append(j, 'tn', '', '[only-here n=2]')
	assert kn_has_doc(j, pa), 'a plain stream payload doc is never dropped'
	pr := journal_stdlib_builtin('journal-read', [j, cx.mk_int(1), cx.mk_string('plain')]) or {
		panic('read')
	}
	assert render_canonical(jrn_entry_event(kn_entry(pr))).contains('only-here')
	got2 := kn_since(j, 'tn')
	assert got2.len == 1 && render_canonical(jrn_entry_event(got2[0])).contains('n=2')
	assert kn_valid(j, 'tn') && kn_valid(j, 'plain')
	// a payload naming a data subject refuses on a bounded stream
	subj := kn_append(j, 'tn', '', '[ev subject="did:key:alice" nonce="r4nd0m"]')
	assert kn_code(subj) == 'CXER4610', 'a subject payload: ${render_canonical(subj)}'
	assert kn_since(j, 'tn').len == 1
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn test_the_keep_refusals_write_nothing() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_keep_ref_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := kn_open('file://${root}')
	// keep on the default stream
	assert kn_code(kn_append(j, '', 'newest', '[x]')) == 'CXER4610'
	// keep with another value
	assert kn_code(kn_append(j, 'tn', 'oldest', '[x]')) == 'CXER4610'
	assert kn_since(j, 'tn').len == 0, 'nothing was written'
	// keep on a stream that exists and was not created so
	kn_append(j, 'plain', '', '[a]')
	assert kn_code(kn_append(j, 'plain', 'newest', '[b]')) == 'CXER4610'
	assert kn_since(j, 'plain').len == 1, 'the refused append wrote nothing'
	// snapshot, retain and compact of a bounded stream
	kn_append(j, 'tn', 'newest', '[t n=1]')
	kn_append(j, 'tn', '', '[t n=2]')
	opts := cx.mk_map([cx.mk_entry('stream', cx.mk_string('tn'))])
	mut env := code.new_env()
	snap := journal_stdlib_builtin_env('journal-snapshot', [j, cx.mk_string('f'), cx.mk_map([]), opts], mut env) or {
		panic('snapshot')
	}
	assert kn_code(snap) == 'CXER4610', 'snapshot: ${render_canonical(snap)}'
	ret := journal_stdlib_builtin('journal-retain', [j, cx.mk_map([cx.mk_entry('stream', cx.mk_string('tn')),
		cx.mk_entry('keep-N', cx.mk_int(1))])]) or { panic('retain') }
	assert kn_code(ret) == 'CXER4610', 'retain: ${render_canonical(ret)}'
	cmp := journal_stdlib_builtin('journal-compact', [j, opts]) or { panic('compact') }
	assert kn_code(cmp) == 'CXER4610', 'compact: ${render_canonical(cmp)}'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// two handles on one root: an append through one drops the entry the other's
// cached head names, and the other still reads and verifies the kept entry
fn test_a_sibling_handle_reads_and_verifies_the_kept_entry() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_keep_sib_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}'
	a := kn_open(url)
	b := kn_open(url)
	kn_append(a, 'tenure', 'newest', '[tenure node=1 epoch=1 offset=0]')
	assert kn_since(a, 'tenure').len == 1
	kn_append(b, 'tenure', '', '[tenure node=2 epoch=2 offset=0]')
	kn_append(b, 'tenure', '', '[tenure node=2 epoch=2 offset=3]')
	assert kn_valid(a, 'tenure'), 'the handle whose cached head was dropped verifies the kept entry'
	got := kn_since(a, 'tenure')
	assert got.len == 1 && jrn_entry_attr(got[0], 'seq') == '3', 'it reads the kept entry (${got.len})'
	e4 := kn_entry(kn_append(a, 'tenure', '', '[tenure node=1 epoch=4 offset=3]'))
	assert jrn_entry_attr(e4, 'seq') == '4'
	assert kn_since(b, 'tenure').len == 1 && kn_valid(b, 'tenure')
	journal_stdlib_builtin('journal-close', [a]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	journal_stdlib_builtin('journal-close', [b]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
