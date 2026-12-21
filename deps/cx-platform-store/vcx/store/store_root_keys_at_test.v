module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_root_keys_at_test.v — store.md §6.5, §6.5a (cx-platform-store#43): a
// query the range or element-name index prunes reads the doc_order keys of
// the documents it visits by position, never the whole order. The positional
// read is the order itself: at every position it answers the key the full
// order (store_root_keys) holds there — over a hot store, a cold image of one
// level, a cold image of several levels with a hot tail, and a cold image with
// deleted documents; and every indexed query over those tiers answers the
// rows, documents and order the same documents answer with the indexes off.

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

fn rka_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_rka_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn rka_open(url string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_name_index_apply(h, 'true') {
		panic('name-index: ${render_canonical(e)}')
	}
	if e := store_range_apply(h, '//line/@price') {
		panic('range-index: ${render_canonical(e)}')
	}
	return h
}

fn rka_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

// document i: an order with a priced line; every 3rd holds an alert, every
// 4th a note
fn rka_doc(i int) string {
	alert := if i % 3 == 0 { ' [alert level=${i % 2}]' } else { '' }
	note := if i % 4 == 0 { ' [note n=${i}]' } else { '' }
	return '[order id=${i} [line price=${i} qty=1]${alert}${note}]'
}

fn rka_put(h cx.Node, i int) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(rka_doc(i))]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

// the rows (document, payload) or the error value, as text
fn rka_query(h cx.Node, path string) string {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	mut rows := []string{}
	if !is_err_value(r) && r.is_element() {
		for it in r.element().items {
			if it.is_element() && it.element().name == 'result' {
				rows << '${sw_attr(it.element(), 'doc')} ${render_canonical(it.element().items[0])}'
			}
		}
	} else {
		rows << render_canonical(r)
	}
	return rows.join('\n')
}

const rka_paths = ['//alert', '//order/alert/@level', '//note', '//order[alert]/note',
	'//line[> $_@price 20]', '//line[<= $_@price 7]', '//order/line[= $_@price 33]', '//nope']

// every position reads the full order's key; every indexed query is the
// unindexed one, row for row; a pruned query visits fewer documents than
// the store holds
fn rka_check(h cx.Node, what string) {
	mut ms := rka_ms(h)
	all := store_root_keys(ms).clone()
	assert all.len == store_root_count(ms), '${what}: count ${store_root_count(ms)} vs order ${all.len}'
	pos := []int{len: all.len, init: index}
	assert store_root_keys_at(ms, pos) == all, '${what}: positional read differs from the order'
	back := []int{len: all.len, init: all.len - 1 - index}
	assert store_root_keys_at(ms, back) == back.map(all[it]), '${what}: reversed positions'
	if all.len > 2 {
		assert store_root_tail(ms, all.len - 2, all.len) == all[all.len - 2..], '${what}: tail'
	}
	for p in rka_paths {
		got := rka_query(h, p)
		nix := ms.name_ix
		rix := ms.range_ix
		ms.name_ix = unsafe { nil }
		ms.range_ix = unsafe { nil }
		want := rka_query(h, p)
		ms.name_ix = nix
		ms.range_ix = rix
		assert got == want, '${what}: indexed ≡ naive for `${p}`:\n  indexed ${got}\n  naive   ${want}'
	}
	_ := rka_query(h, '//alert')
	assert ms.name_ix.last_pruned && ms.name_ix.last_candidates < all.len, '${what}: //alert pruned to ${ms.name_ix.last_candidates} of ${all.len}'
}

fn test_positional_keys_on_a_hot_store() {
	root := rka_root('hot')
	defer {
		os.rmdir_all(root) or {}
	}
	h := rka_open('file://${root}')
	for i in 1 .. 41 {
		rka_put(h, i)
	}
	assert rka_ms(h).cold == unsafe { nil }
	rka_check(h, 'hot')
	store_stdlib_builtin('store-close', [h]) or {}
}

// one cold image (a full checkpoint), a hot tail over it, a deleted cold
// document
fn test_positional_keys_on_one_cold_image() {
	root := rka_root('one')
	defer {
		os.rmdir_all(root) or {}
	}
	h := rka_open('file://${root}')
	mut ms := rka_ms(h)
	assert ms.backend == 'cxpack', 'a file:// store is a cxpack store: ${ms.backend}'
	ms.refs_floor = 1000 // the puts stay hot
	mut hashes := []string{}
	for i in 1 .. 41 {
		hashes << rka_put(h, i)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	assert ms.cold != unsafe { nil } && ms.cold.levels.len == 1 && ms.doc_order.len == 0, 'one cold image'
	rka_check(h, 'one cold image')
	for i in 41 .. 51 {
		hashes << rka_put(h, i)
	}
	assert ms.cold.levels.len == 1 && ms.doc_order.len == 10, 'a hot tail over one image'
	rka_check(h, 'one cold image + hot tail')
	d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hashes[5])]) or { panic('delete') }
	assert !is_err_value(d), render_canonical(d)
	assert ms.cold_dead.len == 1
	rka_check(h, 'one cold image after a delete')
	store_stdlib_builtin('store-close', [h]) or {}
}

// several cold images (checkpoints at a low floor), a hot tail, deletes in
// both images and the hot tier
fn test_positional_keys_across_cold_levels_a_hot_tail_and_deletes() {
	root := rka_root('cold')
	defer {
		os.rmdir_all(root) or {}
	}
	h := rka_open('file://${root}')
	mut ms := rka_ms(h)
	ms.refs_floor = 4
	mut hashes := []string{}
	for i in 1 .. 41 {
		hashes << rka_put(h, i)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 2, 'cold images: ${ms.cold.levels.len}'
	rka_check(h, 'cold levels ${ms.cold.levels.len}')
	for i in 41 .. 61 {
		hashes << rka_put(h, i)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	ms.refs_floor = 1000 // the tail stays hot
	for i in 61 .. 71 {
		hashes << rka_put(h, i)
	}
	assert ms.cold.levels.len >= 2 && ms.doc_order.len == 10, 'a hot tail over the cold images'
	rka_check(h, 'cold levels ${ms.cold.levels.len} + hot tail')
	for k in [hashes[2], hashes[44], hashes[65]] {
		d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(k)]) or { panic('delete') }
		assert !is_err_value(d), render_canonical(d)
	}
	assert ms.cold_dead.len == 2, 'two cold documents deleted: ${ms.cold_dead.len}'
	rka_check(h, 'after deletes')
	store_stdlib_builtin('store-close', [h]) or {}
}
