module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_ft_follow_test.v — store.md §6.9 "Maintained, not rebuilt"
// (cx-platform-store#55, the second cause): a put appends its document to the
// stored full-text Index, the work in proportion to that document, at the put.
// The Index was folded lazily at the next search instead, so the first search
// after a bulk load folded every document loaded since — on a daemon that is
// one ft-search verb holding the store for the whole fold: 50 s and more at
// 300,000 documents on box-2, every other session's attach refused `no M2`
// meanwhile, and at reference#22's 1,000,000 documents the phrase, near and
// geo rows refused and the write-4 writers waited out the run's 6 h limit.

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

fn sff_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or { panic('put: ${err}') }
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

fn sff_search(h cx.Node, text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	el := doc.root() or { panic('no root') }
	mut items := []cx.Node{}
	for it in el.items {
		items << cx.mk_string(render_canonical(it).trim('"\''))
	}
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  el.name
			items: items
		})]
	})
	r := ft_search_store([h, q, cx.mk_int(-1)]) or { panic('search: ${err}') }
	assert !is_err_value(r), 'search: ${render_canonical(r)}'
	return r
}

fn test_each_put_is_folded_into_the_stored_index_at_the_put() {
	root := os.join_path(os.temp_dir(), 'cx_store_sff_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	caps_set_all()
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_ft_index_apply(h, 'true') {
		panic('ft-index: ${render_canonical(e)}')
	}
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	n := 300
	for i in 0 .. n {
		sff_put(h, '[doc id=d${i} [title "harbor lantern ${i}"] [body "the quick brown fox ${i % 7}"]]')
	}
	// no search yet: the Index already holds every document, one fold per put
	assert ms.ft_ix.built, 'the Index over an empty store is built at the open (zero documents)'
	assert ms.ft_ix.folded == n && ms.ft_ix.n_folded == n, 'each put folded at the put: ${ms.ft_ix.n_folded} of ${n} before any search'
	// the first search folds nothing: its work follows its postings
	r := sff_search(h, '[phrase "quick brown fox"]')
	assert render_canonical(r).count('[result ') == n, 'every document answers: ${render_canonical(r)[..200]}'
	assert ms.ft_ix.n_folded == n && ms.ft_ix.rebuilds == 1, 'the search folded nothing: ${ms.ft_ix.n_folded} folded, ${ms.ft_ix.rebuilds} rebuilds'
	// a delete is removed at the delete, a later put folded at its put
	d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(store_root_keys(ms)[5])]) or {
		panic('delete')
	}
	assert !is_err_value(d), render_canonical(d)
	sff_put(h, '[doc id=late [title "zyzzyva"] [body "quick brown fox"]]')
	assert ms.ft_ix.pending.len == 0 && ms.ft_ix.n_folded == n + 1, 'the delete and the put caught up at the write: pending ${ms.ft_ix.pending.len}, folded ${ms.ft_ix.n_folded}'
	store_stdlib_builtin('store-close', [h]) or {}
}
