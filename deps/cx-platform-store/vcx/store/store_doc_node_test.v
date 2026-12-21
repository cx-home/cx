module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_doc_node_test.v — cx-platform-store#43: a document read as a node
// (store_doc_node, the scan's and iter-docs' read) is the node its canonical
// text parses to (store_decode_doc of store_doc_text) — on the object-graph
// stores (mem://, file://), the document model and a docs-map store — so
// skipping the text round trip changes no row.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn sdn_docs() []string {
	return ['[rec id=1 [name r1] [kind k1]]',
		'[a n=1 f=1.5 d=2.50 b=true s="1" t=\'x y\' [b] [c "text" 42 -7 3.0e2]]',
		'[order id=o9 [line qty=1 price=3] [line qty=2 price=abc] [note "tab\\tand \\"quote\\" and ünïcode"]]',
		'[doc [t s=d1 p=cites o=d2] [x :slot "labeled"] [y [z [w deep]]]]', '[empty]',
		'[m k=v [p "a"] [p "b"] [p "c"] [q] [q] [q x=1]]', '[wide ' + '[i v=1] '.repeat(40) + ']']
}

fn sdn_check(url string, opts map[string]string) {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, opts)
	assert !is_err_value(h), 'open ${url}: ${render_canonical(h)}'
	ms := store_for_guard(h) or { panic('no store') }
	mut n := 0
	for d in sdn_docs() {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(d)]) or { panic('put') }
		assert !is_err_value(r), 'put ${d}: ${render_canonical(r)}'
		key := sw_scalar(r)
		want := store_decode_doc(store_doc_text(ms, key) or { panic('text: ${err}') })
		got := store_doc_node(ms, key) or { panic('node: ${err}') }
		assert render_canonical(got) == render_canonical(want), '${url} ${d}:\n  node ${render_canonical(got)}\n  text ${render_canonical(want)}'
		gh := cx.cx_node_hash(got) or { panic('hash') }
		wh := cx.cx_node_hash(want) or { panic('hash') }
		assert gh == wh, '${url} ${d}: the node hashes differ'
		n++
	}
	assert n == sdn_docs().len
}

fn test_a_document_read_as_a_node_is_its_text_parsed() {
	sdn_check('mem://sdn-mem', map[string]string{})
	tmp := os.join_path(os.temp_dir(), 'cx-sdn-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	defer {
		os.rmdir_all(tmp) or {}
	}
	sdn_check('file://${tmp}/pack', map[string]string{})
	sdn_check('file://${tmp}/docmodel', {
		'model': 'document'
	})
}
