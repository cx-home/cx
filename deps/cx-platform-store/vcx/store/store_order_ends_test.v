module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// cx-platform-store#60, #59 (write-4, write-1): every refs checkpoint installs a new cold stack
// (store_refs_adopt_cold), and the adopt moves the order epoch. The next write's index follows
// then check their folded prefix by position — the text index's witness reads the keys at 0 and
// folded-1 and its tail fold the positions past it, a range index reads 0 and built_len-1
// (store_order_prefix_is) — and over a stack of several levels each positional read built the
// stack's position table over EVERY cold document (ColdStack.doc_pos). At 1,000,000 documents that
// is ~330 ms under the op-lock once every 4,096 refs (2,048 single writes carrying an alias): all
// four writers of reference#22's write-4 stalled at the same five points, 63 % of a writer's time
// (box-p-sp2: StoreFtIndex.catch_up -> store_root_keys_at -> ColdStack.doc_pos, 565 of a
// docs-put's 610 samples). A position near either end of the order is read by walking from that
// end (ColdStack.doc_pos_ends); the table is built only for a read deeper in.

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

fn soe_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_soe_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn soe_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn soe_put(h cx.Node, i int) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=d${i} n=${i} [title "harbor lantern w${i}"] [status ${if i % 3 == 0 { 'held' } else { 'open' }}]]')]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn soe_open(root string) cx.Node {
	caps_set_all()
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_ft_index_apply(h, 'true') {
		panic('ft-index: ${render_canonical(e)}')
	}
	if e := store_range_apply(h, '//doc/status //doc/@n') {
		panic('range-index: ${render_canonical(e)}')
	}
	return h
}

fn soe_count(h cx.Node, q string) string {
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string(q)]) or {
		panic('query-count: ${err}')
	}
	return render_canonical(r)
}

fn soe_hits(h cx.Node, word string) int {
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  'term'
			items: [cx.mk_string(word)]
		})]
	})
	r := ft_search_store([h, q, cx.mk_int(-1)]) or { panic('search: ${err}') }
	assert !is_err_value(r), 'search: ${render_canonical(r)}'
	return render_canonical(r).count('[result ')
}

// a write after a checkpoint builds no position table: the text index's witness, its tail fold
// and the range index's prefix check read the order's ends by walking from them
fn test_a_write_after_a_checkpoint_builds_no_position_table() {
	root := soe_root('ckpt')
	defer {
		os.rmdir_all(root) or {}
	}
	h := soe_open(root)
	mut ms := soe_ms(h)
	assert ms.backend == 'cxpack', 'a file:// store is a cxpack store: ${ms.backend}'
	ms.refs_floor = 4
	for i in 0 .. 60 {
		soe_put(h, i)
	}
	assert soe_count(h, '//doc[= \$_/status "held"]') == '20'
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 2, 'several cold levels: ${if ms.cold == unsafe { nil } { 0 } else { ms.cold.levels.len }}'
	assert ms.doc_order.len == 0, 'every document is cold after the checkpoint: ${ms.doc_order.len} hot'
	ms.refs_floor = 100000 // the next writes stay hot
	assert !ms.cold.pos_ok, 'a fresh stack holds no position table'
	for i in 60 .. 63 {
		soe_put(h, i)
		assert !ms.cold.pos_ok, 'write ${i} after the checkpoint built the cold stack\'s position table over all ${ms.cold.ndocs} cold documents'
	}
	// the indexes still answer exactly
	assert ms.ft_ix.folded == 63, 'the text index folded every document: ${ms.ft_ix.folded}'
	assert soe_hits(h, 'w61') == 1 && soe_hits(h, 'w5') == 1 && soe_hits(h, 'lantern') == 63
	assert soe_count(h, '//doc[= \$_/status "held"]') == '21'
	assert soe_count(h, '//doc[>= \$_@n 59]') == '4'
	store_stdlib_builtin('store-close', [h]) or {}
}

// the walk from either end answers the table's entry at every position it reaches, across several
// levels, and answers none for a position deeper in
fn test_the_walk_from_the_ends_is_the_position_table() {
	root := soe_root('walk')
	defer {
		os.rmdir_all(root) or {}
	}
	h := soe_open(root)
	mut ms := soe_ms(h)
	ms.refs_floor = 4
	mut keys := []string{}
	for i in 0 .. 40 {
		keys << soe_put(h, i)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	for i in 40 .. 60 {
		keys << soe_put(h, i)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 2, 'several cold levels: ${if ms.cold == unsafe { nil } { 0 } else { ms.cold.levels.len }}'
	mut st := unsafe { ms.cold }
	n := st.ndocs
	assert n > 8, 'live cold documents: ${n}'
	mut walked := [][]u64{}
	for p in 0 .. n {
		walked << st.doc_pos_ends([p], n) or { panic('position ${p} of ${n} not reached') }
	}
	both := st.doc_pos_ends([n - 1, 0, n - 2, 1], 3) or { panic('the four end positions') }
	if far := st.doc_pos_ends([0, n / 2], 3) {
		assert false, 'a position past the reach answered ${far}'
	}
	assert !st.pos_ok, 'the walk built no table'
	tab := st.doc_pos()
	assert tab.len == n
	for p in 0 .. n {
		assert walked[p] == [tab[p]], 'position ${p}: walk ${walked[p]} table ${tab[p]}'
	}
	assert both == [tab[n - 1], tab[0], tab[n - 2], tab[1]]
	// and the store's positional read agrees with its order at every position, before and after
	// deletes of cold documents
	all := store_root_keys(ms)
	assert store_root_keys_at(ms, []int{len: all.len, init: index}) == all
	for k in [keys[0], keys[17], keys[45]] {
		d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(k)]) or { panic('delete') }
		assert !is_err_value(d), render_canonical(d)
	}
	all2 := store_root_keys(ms)
	assert all2.len == all.len - 3
	assert store_root_keys_at(ms, []int{len: all2.len, init: index}) == all2
	store_stdlib_builtin('store-close', [h]) or {}
}
