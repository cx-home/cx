module store

import cx
import code
import os

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	code.ring2_registry_seal()
}

// cx-platform-store#60 (store-write-d, 11-28: the daemon's side of one write row write allocates
// ~45-60 KB over the wire, ~22-29 KB of it the store's put-docs + follows; the four-writer row's
// p99 is the daemon's collections): every docs-put request `[docs-put … [d alias="A"
// [body::bytes 0x…]]…]` was read through the full text parser — 9,053 B a write-row request,
// the serve layer's largest share (frame read 1,138, frame decode 2,300, policy 4,562, body
// decode 4,190). A docs-put request in the shape the client writes it (xcl_docs_put_verb) is read
// with no text parse, into the element the parse made; any other request text still goes through
// the parser. The client's reply readers are this reader's twins (#59 5fd9fbc, #61 f110c8b).

fn dq_parsed(text string) cx.Element {
	return *(cx.parse(text) or { panic('parse ${text}: ${err}') }).elements[0].element()
}

fn dq_doc(text string) cx.Node {
	return (cx.parse(text) or { panic('doc: ${err}') }).elements[0]
}

const dq_docs = ['[doc id=d2 [status held] [n 2]]', "[doc id=w1-17 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=w1-17 p=cites o=d0000001]]",
	'[a]']

fn dq_same(got cx.Element, want cx.Element, text string) {
	g := cx.mk_element(got)
	w := cx.mk_element(want)
	assert code.render_canonical(g) == code.render_canonical(w), '${text}: ${code.render_canonical(g)}'
	assert cx.emit_ast_bin(cx.Document{ elements: [g] }) == cx.emit_ast_bin(cx.Document{
		elements: [w]
	}), '${text}: the element is not the parse'
}

fn test_a_docs_put_request_is_read_without_the_text_parser() {
	docs := dq_docs.map(dq_doc(it))
	for text in [
		xcl_docs_put_verb([docs[1]], ['w1-17'], '', ''),
		xcl_docs_put_verb(docs, ['d2', '', 'a-1'], 'background', 'collect'),
		xcl_docs_put_verb([docs[0]], [''], 'sync', ''),
		xcl_docs_put_verb([docs[2]], ['it"s'], '', 'first'),
		xcl_docs_put_verb([]cx.Node{}, []string{}, '', ''),
	] {
		got := sx_docs_put_request_read(text) or { panic('not read without the parser: ${text}') }
		want := dq_parsed(text)
		dq_same(got, want, text)
		// the handler reads each document and its alias as from the parse
		mut n := 0
		for i, it in got.items {
			gd := it.element()
			wd := want.items[i].element()
			assert sw_has_attr(gd, 'alias') == sw_has_attr(wd, 'alias')
			assert sw_attr(gd, 'alias') == sw_attr(wd, 'alias')
			gv := sxj_decode_value(gd, 'body') or { panic('body') }
			wv := sxj_decode_value(wd, 'body') or { panic('body') }
			assert code.render_canonical(gv) == code.render_canonical(wv)
			n++
		}
		assert n == want.items.len
		assert got.attr('durability') == want.attr('durability')
		assert got.attr('errs') == want.attr('errs')
	}
}

// any other request text answers none here, and the daemon parses it as before
fn test_other_request_texts_are_left_to_the_parser() {
	for text in ['[get alias="d1"]', '[docs-put-result [d hash="x"]]', '[docs-put [d [body::bytes 0x0A0B]]]',
		'[docs-put  [d [body::bytes 0x0a0b]]]', '[docs-put [d [body::bytes 0x0a0b]] ]',
		'[docs-put [d [body::bytes 0x0a0b]]] ', '[docs-put x=1 [d [body::bytes 0x0a0b]]]',
		'[docs-put errs="e" durability="d"]', '[docs-put durability=d]', '[docs-put [d [body 0x0a0b]]]',
		'[docs-put [d alias="a" x="b" [body::bytes 0x0a0b]]]', '[docs-put [d [body::bytes 0x0a0b] [x 1]]]',
		'[docs-put [d alias="a&amp;b" [body::bytes 0x0a0b]]]', '[docs-put [e [body::bytes 0x0a0b]]]',
		'[docs-put [d [body::bytes 0x0a0]]]', '[docs-put [d alias=a [body::bytes 0x0a0b]]]'] {
		if _ := sx_docs_put_request_read(text) {
			assert false, '${text} is read by the parser, not here'
		}
	}
}

// the bytes: the read of a write row's request allocates under a third of the parse's
fn test_the_read_of_a_write_rows_request_allocates_under_a_third_of_the_parse() {
	text := xcl_docs_put_verb([dq_doc(dq_docs[1])], ['w1-17'], '', '')
	mut fast := u64(0)
	mut slow := u64(0)
	for _ in 0 .. 300 {
		a0 := gc_thread_allocated()
		r := sx_docs_put_request_read(text) or { panic('none') }
		a1 := gc_thread_allocated()
		p := cx.parse(text) or { panic('parse') }
		a2 := gc_thread_allocated()
		assert r.items.len == 1 && p.elements.len == 1
		fast += a1 - a0
		slow += a2 - a1
	}
	if slow == 0 {
		eprintln('docs-put request read bytes: SKIP — this collector counts no thread allocation')
		return
	}
	eprintln('docs-put request read: ${fast / 300} B vs the parse ${slow / 300} B')
	assert fast * 3 <= slow, 'the read takes ${fast / 300} B a request, the parse ${slow / 300} B'
}

// the daemon serves a client's put-docs with no request text parse (store-serve-local: the
// daemon's own reader threads, a cx-store+xsp:// handle on them)
fn test_the_daemon_reads_a_wire_put_docs_without_the_text_parser() {
	code.caps_set_all()
	tmp := os.join_path(os.temp_dir(), 'cx-dqr-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir') }
	defer {
		os.rmdir_all(tmp) or {}
	}
	h := store_stdlib_builtin_inner('store-open', [cx.mk_string('file://${tmp}/store')]) or {
		panic('open: ${err}')
	}
	assert !code.is_err_value(h), code.render_canonical(h)
	url := store_stdlib_builtin_inner('store-serve-local', [h, cx.mk_map([
		cx.mk_entry('writer', cx.mk_string('')),
	])]) or { panic('serve-local: ${err}') }
	assert !code.is_err_value(url), code.render_canonical(url)
	opts := store_stdlib_builtin_inner('store-principal-opts', [url, cx.mk_string('writer')]) or {
		panic('opts')
	}
	hx := store_stdlib_builtin_inner('store-open-opts', [url, opts]) or { panic('xsp open: ${err}') }
	assert !code.is_err_value(hx), code.render_canonical(hx)
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	p0 := sx_request_text_parses
	for i in 0 .. 3 {
		id := 'w${i}'
		r := store_stdlib_builtin_inner('store-put-docs', [hx, store_seq([dq_doc(dq_docs[1])]),
			cx.mk_map([cx.mk_entry('aliases', store_seq([store_str(id)]))])]) or { panic('put') }
		assert !code.is_err_value(r), code.render_canonical(r)
	}
	assert sx_request_text_parses - p0 == 0, 'the daemon parsed ${sx_request_text_parses - p0} docs-put request texts'
	g := store_stdlib_builtin_inner('store-get-alias', [hx, store_str('w2')]) or { panic('get') }
	assert !code.is_err_value(g), code.render_canonical(g)
	assert sx_request_text_parses - p0 >= 1, 'a get request is still parsed'
}
