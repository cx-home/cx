module store

import cxstore

// store_gd_keep_151_test.v — https://github.com/cx-home/cx-platform-store/issues/151
// P14 (lane on live, P6 gate 6 (b)): a store keeps its lean flush's delta text
// (ms.gd_buf, cx-private#2037 P22X step 5) from flush to flush so a W1 flush
// allocates none; a bulk flush — a journal run seal's commit, a list blob, a
// list alias and a head move a sealed stream — must not leave its size
// behind: the kept text is bounded as the pack's refs and lineage packs are (64 KB).

const gdk_keep_max = 64 * 1024

fn gdk_store(n int) &MemStore {
	mut ms := &MemStore{}
	for i in 0 .. n {
		k := 'doc-${i:06}-0123456789abcdef0123456789abcdef0123456789abcdef'
		ms.obj_roots[k] = []u8{len: 32, init: u8(index + i)}
		ms.doc_order << k
	}
	return ms
}

fn test_a_bulk_lean_flush_keeps_no_more_than_64_kb_of_text_151() {
	cxstore.rec_arena_set(1)
	mut ms := gdk_store(4000)
	d := store_graph_delta_to(ms, true)
	assert d.lean
	println('gd_keep_151 bulk: gd_buf cap ${ms.gd_buf.cap} B (bound ${gdk_keep_max})')
	assert ms.gd_buf.cap <= gdk_keep_max, 'a 4,000-doc lean flush left ${ms.gd_buf.cap} B of delta text kept (bound ${gdk_keep_max})'
}

fn test_a_small_lean_flush_keeps_its_text_for_the_next_151() {
	cxstore.rec_arena_set(1)
	mut ms := gdk_store(8)
	_ := store_graph_delta_to(ms, true)
	assert ms.gd_buf.cap > 0, 'a W1-sized flush keeps its text buffer'
}
