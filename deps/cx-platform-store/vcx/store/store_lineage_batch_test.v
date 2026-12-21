module store

import code { caps_set_all }
import cx
import os

// #784 S2a: inside a cxpack group-commit scope the lineage acts are staged and
// the flush that closes the scope writes them in ONE append, in order — since
// cx-platform-store#25 the scope's own log append, with its state; a reopen reads every act back (no
// reseed: the epoch survives) and the positions continue.

fn lb_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn lb_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn lb_put(h cx.Node, text string) string {
	r := lb_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

fn test_lineage_acts_in_a_scope_land_in_one_append_at_its_flush() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_lineage_batch_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := lb_ms(h)
	assert ms.backend == 'cxpack'
	assert ms.lineage_active
	sidecar := os.join_path(dir, store_lineage_name)
	lb_put(h, '[doc n=0]') // outside a scope: written at once
	size0 := os.file_size(sidecar)
	assert ms.lineage_pend.len == 0
	store_flush_hold(mut ms)
	mut hashes := []string{}
	for i in 1 .. 6 {
		hashes << lb_put(h, '[doc n=${i}]')
	}
	lb_call('store-set-alias', [h, store_str('tag'), store_str(hashes[0])])
	// staged, not written: six acts wait for the scope's flush
	assert ms.lineage_pend.len == 6, 'staged ${ms.lineage_pend.len}'
	assert os.file_size(sidecar) == size0, 'no sidecar append inside the scope'
	store_flush_release(mut ms) or { panic('release: ${err}') }
	assert ms.lineage_pend.len == 0
	// cx-platform-store#25 (store.md §10.1, "The active log carries the
	// lineage acts"): the scope's acts ride its one log append, not a sidecar
	// append; the log's lineage records, unpacked, hold them in order
	assert os.file_size(sidecar) == size0, 'the acts ride the log append'
	lin, _, _ := ms.obj_pack.active_lin_state()
	tail := lin
	mut at := -1
	for x in hashes {
		i := tail.index(x) or { panic('act for ${x} not in the sidecar tail') }
		assert i > at, 'acts land in staging order'
		at = i
	}
	assert store_adv_head(ms, 'docs') == 6
	boot := ms.feed_boot
	lb_call('store-close', [h])
	// reopen: the batched acts read back; the epoch survives (no reseed)
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	ms2 := lb_ms(h2)
	assert ms2.feed_boot == boot, 'the sidecar read back whole (a gap would reseed a fresh epoch)'
	assert store_adv_head(ms2, 'docs') == 6
	assert store_adv_head(ms2, 'aliases/tag') == 1
	lb_put(h2, '[doc n=7]')
	assert store_adv_head(ms2, 'docs') == 7
	lb_call('store-close', [h2])
}
