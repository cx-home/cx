module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_order_ends_batch_57_test.v — cx-platform-store#57 (bulk load vs PostgreSQL JSONB): a
// put-docs batch whose flush takes a refs checkpoint is the cold stack's top level by the time the
// indexes follow it. The text index then reads the position before the batch (its witness: the
// adoption moved the order epoch) and every position in it (its tail fold), and each range index
// the same two ends and tail — all further than cold_pos_reach (4,096) from the end for a batch
// of 10,000, so every batch built the stack's position table over EVERY cold document
// (ColdStack.doc_pos: 1,143 of the serving thread's 13,441 samples through the
// 1,000,000-document load, box-p-swg3w, store 691c668 — a cost that grows with the store). The
// walk from the end crosses the top level whole (its records need no look at any other level) and
// reaches cold_pos_reach below it; the table is built only for a read deeper in.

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

fn oeb_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_oeb_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn oeb_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn oeb_open(root string) cx.Node {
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

// documents lo..hi in one put-docs call, each aliased to its id
fn oeb_batch(h cx.Node, lo int, hi int) {
	mut docs := []cx.Node{cap: hi - lo}
	mut names := []cx.Node{cap: hi - lo}
	for i in lo .. hi {
		t := '[doc id=b${i} n=${i} [title "harbor lantern w${i}"] [status ${if i % 4 == 0 { 'held' } else { 'open' }}]]'
		d := cx.parse(t) or { panic('parse ${t}: ${err}') }
		docs << d.elements[0]
		names << store_str('b${i}')
	}
	r := store_stdlib_builtin('store-put-docs', [h, store_seq(docs), cx.mk_map([
		cx.mk_entry('aliases', store_seq(names)),
	])]) or { panic('put-docs: ${err}') }
	assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
}

fn oeb_count(h cx.Node, q string) string {
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string(q)]) or {
		panic('query-count: ${err}')
	}
	return render_canonical(r)
}

fn oeb_hits(h cx.Node, word string) int {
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

const oeb_n = cold_pos_reach + 904 // a batch past the reach

// each batch's flush checkpoints it (refs_floor), so its follows read a stack whose top level
// holds the batch: no batch after the first builds the position table
fn test_a_batchs_follows_after_its_checkpoint_build_no_position_table() {
	root := oeb_root('follow')
	defer {
		os.rmdir_all(root) or {}
	}
	h := oeb_open(root)
	mut ms := oeb_ms(h)
	assert ms.backend == 'cxpack', 'a file:// store is a cxpack store: ${ms.backend}'
	ms.refs_floor = 4
	oeb_batch(h, 0, oeb_n)
	store_ckpt_join(mut ms)
	for b in 1 .. 5 {
		oeb_batch(h, b * oeb_n, (b + 1) * oeb_n)
		assert ms.cold != unsafe { nil }, 'batch ${b}: no cold tier — the flush took no checkpoint'
		assert ms.cold.levels.len >= 2 || ms.doc_order.len == 0, 'batch ${b}: ${ms.cold.levels.len} levels, ${ms.doc_order.len} hot'
		assert !ms.cold.pos_ok, 'batch ${b}: its index follows built the position table over all ${ms.cold.ndocs} cold documents'
		assert ms.ft_ix.folded == (b + 1) * oeb_n, 'batch ${b}: the text index folded ${ms.ft_ix.folded} of ${(
			b + 1) * oeb_n}'
		store_ckpt_join(mut ms)
	}
	total := 5 * oeb_n
	// the indexes answer exactly
	assert oeb_hits(h, 'lantern') == total
	assert oeb_hits(h, 'w${total - 1}') == 1 && oeb_hits(h, 'w0') == 1 && oeb_hits(h, 'w${oeb_n}') == 1
	assert oeb_count(h, '//doc[= \$_/status "held"]') == '${total / 4}'
	assert oeb_count(h, '//doc[>= \$_@n ${total - 10}]') == '10'
	store_stdlib_builtin('store-close', [h]) or {}
}

// the walk answers the table's entry for every position in the top level and cold_pos_reach below
// it, and none deeper in
fn test_the_walk_from_the_end_crosses_the_top_level() {
	root := oeb_root('walk')
	defer {
		os.rmdir_all(root) or {}
	}
	h := oeb_open(root)
	mut ms := oeb_ms(h)
	ms.refs_floor = 4
	// a base, then batches whose levels stay apart from it
	oeb_batch(h, 0, 3 * oeb_n)
	store_ckpt_join(mut ms)
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	oeb_batch(h, 3 * oeb_n, 4 * oeb_n)
	store_ckpt_join(mut ms)
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 2, 'several cold levels: ${if ms.cold == unsafe { nil } { 0 } else { ms.cold.levels.len }}'
	assert ms.doc_order.len == 0, '${ms.doc_order.len} documents still hot'
	mut st := unsafe { ms.cold }
	n := st.ndocs
	topn := st.levels[st.levels.len - 1].ndo
	assert n == 4 * oeb_n
	assert topn > cold_pos_reach && topn < n, 'the top level holds ${topn} of ${n} documents (reach ${cold_pos_reach})'
	reach := 64
	// the first position of the top level, the one before it (the witness), and `reach` below it
	lowest := n - topn - reach
	mut ps := [n - 1, n - topn, n - topn - 1, lowest, 0, reach - 1]
	for p in n - topn .. n {
		if p % 97 == 0 {
			ps << p
		}
	}
	got := st.doc_pos_ends(ps, reach) or { panic('positions down to ${lowest} of ${n} not reached') }
	if far := st.doc_pos_ends([lowest - 1], reach) {
		assert false, 'position ${lowest - 1}, past the reach below the top level, answered ${far}'
	}
	assert !st.pos_ok, 'the walk built no table'
	// the whole tail the follows of a batch read, at the store's own reach
	tail := store_root_keys_at(ms, []int{len: topn + 1, init: n - topn - 1 + index})
	assert !st.pos_ok, 'reading the top level and the position before it built the table'
	tab := st.doc_pos()
	assert tab.len == n
	for i, p in ps {
		assert got[i] == tab[p], 'position ${p}: walk ${got[i]} table ${tab[p]}'
	}
	all := store_root_keys(ms)
	assert tail == all[n - topn - 1..], 'the tail keys differ from the order'
	store_stdlib_builtin('store-close', [h]) or {}
}
