module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store.md §6.5 "Maintained with the write" (cx-platform-store#65): the declared range indexes follow
// EVERY write as the store's op-lock is released, as the stored text index does (§6.9) — not only a
// docs-put. cx-platform-reference#22's write rows land 20,000 documents by single puts (put-doc-text,
// set-alias; over the wire objects-put, refs-set, aliases-set) and the range indexes followed only a
// docs-put, so the first geo or path query after them folded all 20,000: one ~330 ms query a run, the
// geo row's rate gap (cell store-seat-129, store b7a08c3: 59.1 queries/s vs 799.4).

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

fn rwf_folded(h cx.Node) []int {
	ms := store_for_guard(h) or { panic('no store') }
	set := unsafe { ms.range_ix }
	return set.ixs.map(it.built_len)
}

fn rwf_count(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	return store_root_count(ms)
}

fn test_single_writes_fold_into_the_declared_range_indexes_before_they_answer() {
	caps_set_all()
	h := store_open_impl('mem://range-write-follow', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/@lat //doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	n := 40
	for i in 0 .. n {
		text := '[doc id=d${i} lat=${i % 30}.5 [status ${if i % 4 == 0 { 'held' } else { 'open' }}]]'
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
			panic('put-doc-text: ${err}')
		}
		assert !is_err_value(r), render_canonical(r)
		if i % 5 == 0 {
			a := store_stdlib_builtin_inner('store-set-alias', [h, store_str('a${i}'), r]) or {
				panic('set-alias: ${err}')
			}
			assert !is_err_value(a), render_canonical(a)
		}
		// no query has run: the write itself folded its document
		c := rwf_count(h)
		assert rwf_folded(h) == [c, c], 'after put ${i + 1} the range indexes hold ${rwf_folded(h)} of ${c} documents (the fold waits for the first query)'
	}
	// the query answers from the folded index: 10 of the 40 are held, 4 have lat 0.5..1.5
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string('//doc[= \$_/status "held"]')]) or {
		panic('query-count: ${err}')
	}
	assert render_canonical(r) == '10', 'query-count answered ${render_canonical(r)}'
	g := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string('//doc[<= \$_@lat 1.5]')]) or {
		panic('query-count: ${err}')
	}
	assert render_canonical(g) == '4', 'lat query-count answered ${render_canonical(g)}'
}

fn test_a_delete_leaves_the_rebuild_to_the_next_query() {
	caps_set_all()
	h := store_open_impl('mem://range-write-follow-del', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	mut ids := []cx.Node{}
	for i in 0 .. 12 {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=e${i} [status ${if i % 2 == 0 { 'held' } else { 'open' }}]]')]) or {
			panic('put-doc-text: ${err}')
		}
		ids << r
	}
	assert rwf_folded(h) == [12]
	d := store_stdlib_builtin_inner('store-delete-doc', [h, ids[0]]) or { panic('delete-doc: ${err}') }
	assert !is_err_value(d), render_canonical(d)
	// a write after the delete must not fold onto a stale prefix: the next query rebuilds and answers right
	store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=e99 [status held]]')]) or {
		panic('put-doc-text: ${err}')
	}
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string('//doc[= \$_/status "held"]')]) or {
		panic('query-count: ${err}')
	}
	assert render_canonical(r) == '6', 'query-count after a delete answered ${render_canonical(r)}'
	c := rwf_count(h)
	assert rwf_folded(h) == [c]
}
