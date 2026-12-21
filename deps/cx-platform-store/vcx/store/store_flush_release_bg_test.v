module store

import code { caps_set_all, is_err_value }
import cx
import os

// cx-platform-store#17 (store.md §10.1 "One device flush per background job"):
// a scope's commit — a put-docs — that makes the refs checkpoint due starts it
// as a background job, as the group-commit leader's commit does, instead of
// writing its images on the writer. The writer goes on committing while the
// job runs; after the close and a reopen every document and every alias reads
// back, and the manifest names the images the job wrote.

fn fbg_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn fbg_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn fbg_batch(from int, to int) (cx.Node, cx.Node) {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in from .. to {
		docs << (cx.parse('[order id="${i}" [customer "c-${i % 97}"] [total "${i * 3}"]]') or {
			panic('parse')
		}).elements[0]
		names << store_str('orders/o-${i}')
	}
	return store_seq(docs), cx.mk_map([cx.mk_entry('aliases', store_seq(names))])
}

fn test_a_put_docs_commit_checkpoints_in_the_background() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_flush_release_bg_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := fbg_ms(h)
	assert ms.backend == 'cxpack'
	ms.refs_floor = 40
	mut keys := []string{}
	mut started := 0
	for b in 0 .. 12 {
		docs, opts := fbg_batch(b * 25, (b + 1) * 25)
		r := fbg_call('store-put-docs', [h, docs, opts])
		assert !is_err_value(r), 'put-docs ${b}: ${r}'
		for k in store_seq_items(r) {
			keys << k.string_value()
		}
		if ms.ckpt_job != unsafe { nil } {
			started++
		}
		// the scope's flag is the scope's: the store is back to its own
		assert !ms.bg_ckpt
	}
	assert started > 0, 'no put-docs commit started a background checkpoint'
	assert keys.len == 300
	fbg_call('store-close', [h])
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	for i, k in keys {
		got := fbg_call('store-get-alias', [h2, store_str('orders/o-${i}')])
		assert got.string_value() == k, 'alias orders/o-${i} after the reopen: ${got}'
		d := fbg_call('store-get-doc-text', [h2, store_str(k)])
		assert d.is_string(), 'doc ${k} after the reopen: ${d}'
	}
	mf := os.read_file(os.join_path(dir, cxpack_manifest)) or { panic('manifest') }
	assert mf.starts_with(cxpack_refs_header), 'the manifest is a checkpoint header: ${mf}'
	fbg_call('store-close', [h2])
}
