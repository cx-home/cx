module store

// cx-platform-store#26 (batch put vs MongoDB, 0.969x at 1,000,000 rows and
// 0.812x at 10,000,000 on box-p, store main 8239cedb): a columnar commit restarts
// the hot tier empty — the docs map, the row nodes, the alias map, the lineage's
// per-stream heads (adv_pos) and the order lists are fresh after every
// put-docs call — so each 10,000-document call regrew every one of them from
// eight slots by doubling: about ten rehashes a map a call (map_set under
// store_feed_append_k, store_alias_put_known and store_put_canonical_doc_g,
// box-p-swo4p). A batch reserves its hot maps and lists once, at its size, with
// its lineage acts (store_put_docs_reserve).
import code { caps_set_all }
import cx
import os

// mr26_room answers how many keys a map holds before its next rehash, from
// its slot count (map.even_index; a map rehashes past 2 keys in 5 slots). The
// field's offset is found on a fresh map (30 slots) and checked against a
// reserve, so a layout change fails here, never reads as green.
fn mr26_even(m voidptr, off int) u32 {
	return unsafe { *(&u32(voidptr(usize(m) + usize(off)))) }
}

fn mr26_offset() int {
	for off in [8, 16] {
		mut m := map[string]i64{}
		if mr26_even(unsafe { voidptr(&m) }, off) != 30 {
			continue
		}
		m.reserve(1000)
		if mr26_even(unsafe { voidptr(&m) }, off) >= 2500 {
			return off
		}
	}
	return -1
}

fn mr26_room(m voidptr, off int) int {
	return int(u64(mr26_even(m, off)) * 2 / 5)
}

fn mr26_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{cap: n}
	mut names := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[order id="${i}" [total ${i}]]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('store-put-docs returned none') }
	assert store_seq_items(r).len == n, 'the batch did not put its ${n} documents'
}

fn test_a_batch_reserves_its_hot_maps_once() {
	caps_set_all()
	off := mr26_offset()
	assert off > 0, 'map.even_index not found at offset 8 or 16 (V map layout moved)'
	dir := os.join_path(os.temp_dir(), 'cx_map_reserve26_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut ms, _, ok := store_get_open(h)
	assert ok
	mr26_put(h, 0, 100)
	n := 6_000
	// a batch of n documents, each with its alias: n + n acts, n aliases
	mut pl := &PutDocsLists{} // a call's own lists (no bulk session's)
	store_put_docs_reserve(mut ms, 2 * n, n, mut pl)
	assert mr26_room(unsafe { voidptr(&ms.aliases) }, off) >= ms.aliases.len + n, 'the alias map holds ${mr26_room(unsafe { voidptr(&ms.aliases) },
		off)} keys before a rehash; a ${n}-alias batch needs ${ms.aliases.len + n}'
	assert mr26_room(unsafe { voidptr(&ms.adv_pos) }, off) >= ms.adv_pos.len + n + 1, 'the lineage heads hold ${mr26_room(unsafe { voidptr(&ms.adv_pos) },
		off)} keys before a rehash; a ${n}-alias batch needs ${ms.adv_pos.len + n + 1}'
	if store_objgraph_active(ms) {
		assert mr26_room(unsafe { voidptr(&ms.obj_roots) }, off) >= ms.obj_roots.len + n, 'the roots map holds ${mr26_room(unsafe { voidptr(&ms.obj_roots) },
			off)} keys before a rehash; a ${n}-document batch needs ${ms.obj_roots.len + n}'
	} else {
		assert mr26_room(unsafe { voidptr(&ms.docs) }, off) >= ms.docs.len + n, 'the docs map holds ${mr26_room(unsafe { voidptr(&ms.docs) },
			off)} keys before a rehash; a ${n}-document batch needs ${ms.docs.len + n}'
	}
	assert ms.doc_order.cap >= ms.doc_order.len + n, 'the doc order list has room for ${ms.doc_order.cap - ms.doc_order.len} of ${n}'
	assert ms.alias_order.cap >= ms.alias_order.len + n, 'the alias order list has room for ${ms.alias_order.cap - ms.alias_order.len} of ${n}'
	// the batch itself, then a second one: puts every document and alias
	mr26_put(h, 100, n)
	mr26_put(h, 100 + n, n)
	got := store_stdlib_builtin_inner('store-get-alias', [h, cx.mk_string('orders/${100 + n + 7}')]) or {
		panic('store-get-alias returned none')
	}
	assert !(got.is_element() && got.element().name == 'err'), 'the second batch lost an alias: ${got}'
}

// a columnar table's row nodes restart with its hot tier at every commit as well
fn test_a_columnar_batch_reserves_its_row_nodes_26() {
	$if cxstore_columnar ? {
		caps_set_all()
		off := mr26_offset()
		assert off > 0
		dir := os.join_path(os.temp_dir(), 'cx_map_reserve26c_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		path := os.join_path(dir, 'orders.parquet')
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		mut ms, _, ok := store_get_open(h)
		assert ok
		mr26_put(h, 0, 100)
		n := 6_000
		mut pl2 := &PutDocsLists{} // a call's own lists (no bulk session's)
		store_put_docs_reserve(mut ms, 2 * n, n, mut pl2)
		mut cs := ms.col
		assert mr26_room(unsafe { voidptr(&cs.nodes) }, off) >= cs.nodes.len + n, 'the row nodes hold ${mr26_room(unsafe { voidptr(&cs.nodes) },
			off)} keys before a rehash; a ${n}-document batch needs ${cs.nodes.len + n}'
		assert mr26_room(unsafe { voidptr(&ms.docs) }, off) >= ms.docs.len + n, 'the docs map holds ${mr26_room(unsafe { voidptr(&ms.docs) },
			off)} keys before a rehash; a ${n}-document batch needs ${ms.docs.len + n}'
		mr26_put(h, 100, n)
	}
}
