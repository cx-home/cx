module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// cx-platform-store#59, #60 (write-1, write-4): before an index folds a write's document it checks
// that the order it folded is still a prefix of the store's order (a delete or a reload moves it) —
// by reading the keys at two positions (store_root_keys_at). Over a cold image of several levels a
// positional read needs the image's position table, which a refs checkpoint (every 4,096 refs on a
// cx-pack store) replaces, so every 4,096 writes one write rebuilt the table over the WHOLE store
// (box-p-wp1 at 100,000 documents: ColdStack.doc_pos ~8 % of the daemon's request thread; at
// 1,000,000 ten times that, all in one write). Now the store counts the changes that move its order
// (order_epoch: a delete, a reload, a view swap); an index that folded at the current count needs
// no positional read, and any move sends it back to the key check.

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

fn oe_put(h cx.Node, i int) cx.Node {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=e${i} lat=${i % 9}.5 [status ${if i % 3 == 0 { 'held' } else { 'open' }}] [title \'cedar delta ${i}\']]')]) or {
		panic('put-doc-text: ${err}')
	}
	assert !is_err_value(r), render_canonical(r)
	return r
}

fn oe_count(h cx.Node, q string) string {
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string(q)]) or {
		panic('query-count: ${err}')
	}
	return render_canonical(r)
}

fn test_single_writes_need_no_positional_read_of_the_order() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	caps_set_all()
	h := store_open_impl('mem://order-epoch', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_ft_index_apply(h, 'true') {
		assert false, 'ft-index: ${render_canonical(r)}'
	}
	if r := store_range_apply(h, '//doc/status //doc/@lat') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	for i in 0 .. 5 {
		oe_put(h, i)
	}
	assert oe_count(h, '//doc[= \$_/status "held"]') == '2'
	before := store_order_prefix_reads
	for i in 5 .. 45 {
		oe_put(h, i)
	}
	got := store_order_prefix_reads - before
	assert got == 0, '40 single writes made ${got} positional prefix checks (the indexes re-checked their prefix on each write)'
	assert oe_count(h, '//doc[= \$_/status "held"]') == '15'
}

fn test_a_delete_still_sends_the_indexes_back_to_the_key_check() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	caps_set_all()
	h := store_open_impl('mem://order-epoch-del', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_ft_index_apply(h, 'true') {
		assert false, 'ft-index: ${render_canonical(r)}'
	}
	if r := store_range_apply(h, '//doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	mut ks := []cx.Node{}
	for i in 0 .. 12 {
		ks << oe_put(h, i)
	}
	d := store_stdlib_builtin_inner('store-delete-doc', [h, ks[0]]) or { panic('delete-doc: ${err}') }
	assert !is_err_value(d), render_canonical(d)
	oe_put(h, 99) // 99 % 3 == 0: held
	// e0 (held) went, e99 (held) came: 4 + 1 - 1
	assert oe_count(h, '//doc[= \$_/status "held"]') == '4'
}
