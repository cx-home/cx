module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// cx-platform-store#59, #60 (write-1, write-4): each index that follows a write (store.md §6.9 the
// stored text index, §6.5 every declared range index) read the written document back on its own —
// store_doc_text (on a cx-pack store the object graph reconstructed and rendered again) and a parse
// of that text — so reference#22's store (the text index and three range indexes) decoded every
// written document four times inside the write (box-p-wp0: cx.parse ~19 % of the daemon's request
// thread, load_document_from ~9 %). A document is content-addressed, so its decoded tree is the
// same for every reader: the follows now decode it once and share the tree.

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

fn test_a_written_document_is_decoded_once_for_every_index_that_follows_it() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	caps_set_all()
	h := store_open_impl('mem://follow-decode', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_ft_index_apply(h, 'true') {
		assert false, 'ft-index: ${render_canonical(r)}'
	}
	if r := store_range_apply(h, '//doc/status //doc/@lat //doc/@lon') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	for i in 0 .. 20 {
		before := store_doc_decodes
		text := '[doc id=w${i} lat=${i % 9}.000 lon=1.000 [status open] [title \'amber basin cedar delta\'] [body \'ember fjord grove\']]'
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
			panic('put-doc-text: ${err}')
		}
		assert !is_err_value(r), render_canonical(r)
		got := store_doc_decodes - before
		assert got <= 1, 'write ${i}: the four indexes that followed it decoded the document ${got} times'
	}
	// every index answers every write
	q := store_stdlib_builtin_inner('store-query-count',
		[h, cx.mk_string('//doc[= \$_/status "open"]')]) or { panic('query-count: ${err}') }
	assert render_canonical(q) == '20'
	g := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string('//doc[<= \$_@lat 2]')]) or {
		panic('query-count: ${err}')
	}
	assert render_canonical(g) == '8'
}
