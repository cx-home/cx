module store

import code { caps_set_all, render_canonical }
import cx
import os

// cx-platform-store#87: a store daemon attaches a read-only journal for every
// read request it serves (store_xsp_journal.v sxj_stream_items, a page of a
// slice, a since, a query) and closes it when the answer is built. A close
// must let the handle go: the registry held every journal ever attached, with
// the entry texts its read cached, and a reader paging through a long stream
// grew the serving daemon by every page it read (a kind cluster's voters
// reached 4.8 to 7.3 GB). The registry's size after N attach/read/close rounds
// does not grow with N, and a closed handle still answers as closed.

fn jhr_registry_len() int {
	return journal_reg().journals.len
}

fn jhr_append(j cx.Node, i int) {
	ev := (cx.parse('[like i=w${i}]') or { panic('parse') }).elements[0]
	opts := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('a'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, opts]) or {
		panic('append: ${err.msg()}')
	}
	assert r.is_element() && r.element().name == 'entry', 'append ${i}: ${render_canonical(r)}'
}

// one served read: attach read-only, slice from..to, close
fn jhr_read(sh cx.Node, from int, to int) int {
	h := jrn_attach([sh, cx.mk_string('acme'),
		cx.mk_map([cx.mk_entry('read-only', cx.mk_string('true'))])]) or { panic('attach') }
	r := jrn_slice([h, cx.mk_int(from), cx.mk_int(to)]) or { panic('slice') }
	jrn_close([h]) or {}
	return if r.is_element() { r.element().items.len } else { 0 }
}

fn test_a_closed_journal_handle_is_let_go() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jhr_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('acme')]) or { panic('open') }
	for i in 1 .. 301 {
		jhr_append(j, i)
	}
	jw, _, ok := jrn_get_open(j)
	assert ok
	sh := jrn_store_handle(jw.store_id)
	assert jhr_read(sh, 1, 300) == 300
	base := jhr_registry_len()
	for _ in 0 .. 50 {
		assert jhr_read(sh, 1, 300) == 300
	}
	after50 := jhr_registry_len()
	for _ in 0 .. 450 {
		assert jhr_read(sh, 1, 300) == 300
	}
	after500 := jhr_registry_len()
	assert after50 == base, 'the registry holds every closed read handle: ${base} before, ${after50} after 50 reads'
	assert after500 == base, 'the registry holds every closed read handle: ${base} before, ${after500} after 500 reads'
}

fn test_a_released_handle_still_answers_closed() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jhr2_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('acme')]) or { panic('open') }
	jhr_append(j, 1)
	jw, _, _ := jrn_get_open(j)
	sh := jrn_store_handle(jw.store_id)
	h := jrn_attach([sh, cx.mk_string('acme'),
		cx.mk_map([cx.mk_entry('read-only', cx.mk_string('true'))])]) or { panic('attach') }
	jrn_close([h]) or {}
	// an operation on it is CXER4612 (closed), never CXER4610 (unknown)
	_, e, ok := jrn_get_open(h)
	assert !ok
	assert render_canonical(e).contains('CXER4612'), 'a closed handle answers closed: ${render_canonical(e)}'
	r := jrn_slice([h, cx.mk_int(1), cx.mk_int(1)]) or { panic('slice') }
	assert render_canonical(r).contains('CXER4612'), 'a read on a closed handle answers closed: ${render_canonical(r)}'
	// close stays idempotent
	c := jrn_close([h]) or { panic('close') }
	assert !render_canonical(c).contains('cx-err'), 'a second close is a no-op: ${render_canonical(c)}'
	// a handle no open or attach ever answered is still unknown
	_, e2, ok2 := jrn_get_open(cx.mk_element(cx.Element{
		name:  'journal'
		attrs: [cx.Attribute{
			name:  'handle'
			value: cx.sv_of(i64(2000000000))
		}]
	}))
	assert !ok2
	assert render_canonical(e2).contains('CXER4610'), 'an id never issued is unknown: ${render_canonical(e2)}'
}
