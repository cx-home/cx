module store

import code { caps_set_all }
import cx
import os

// cx-platform-store#17: a cxpack writer opens its active log once, and every
// put-doc is ONE fsync on its descriptor — the log is the write-ahead log, so
// the manifest is not touched per put (before: three fopen/fclose pairs per
// put, two fsyncs, and those synced stdin).
fn test_a_cxpack_writer_holds_its_manifest_and_log_and_syncs_each_put() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_held_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	n := 200
	for i in 0 .. n {
		d := cx.parse('[like w="1" i="${i}" body="reaction-payload-${i}"]') or { panic(err) }
		r := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { panic('put ${i}') }
		assert !r.is_element() || r.element().name != 'err', 'put ${i}: ${r}'
	}
	assert ms.manifest_log.opens <= 1, 'manifest opened ${ms.manifest_log.opens} times for ${n} puts'
	assert ms.manifest_log.syncs <= 1, 'a put fsyncs no manifest (${ms.manifest_log.syncs} for ${n} puts)'
	opens, syncs, fd := ms.obj_pack.active_log_stats()
	assert opens == 1, 'active log opened ${opens} times'
	assert syncs == u64(n)
	assert fd > 2
	if ms.lineage_path != '' {
		assert ms.lineage_log.opens <= 1
	}
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
	assert ms.manifest_log.fd_now() == -1
	// reopen: every put is there
	h2 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('reopen') }
	l := store_stdlib_builtin('store-list-docs', [h2]) or { panic('list') }
	assert l.element().items.len == n, 'reopened store lists ${l.element().items.len} of ${n}'
	store_stdlib_builtin('store-close', [h2]) or {}
}
