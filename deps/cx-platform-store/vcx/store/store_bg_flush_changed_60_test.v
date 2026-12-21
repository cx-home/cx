module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

// cx-platform-store#60 (store.md §10.1, the `background` level): a pass of the
// background flusher makes a device flush of each log that holds bytes past
// the flusher's last flush of it, and of no other. A store's commits append to
// the pack's active log; the manifest, the record log and the lineage log
// change at a seal, a record or a sidecar write, and the store holds each open
// from its first append. A pass that flushed every held log for one put made
// up to three `full` device flushes that covered no byte, and every
// writer whose append met one waited it out: with four writers at background
// the slow writes (over 0.8 ms, 1.5 to 6 ms each) come two to four in a row
// every flush interval (box-p-swi3, store 691c668 and 7666edf: at 15-21,
// 117-124, 206-226, 319-332 and 422-440 ms of a 485 ms row).

fn bfc_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_bfc_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn bfc_put(h cx.Node, i int) {
	d := cx.parse('[like i="${i}"]') or { panic(err) }
	r := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { panic('put') }
	assert !is_err_value(r), 'put ${i}: ${render_canonical(r)}'
}

// the device flushes a `full` level makes on this OS
fn bfc_flushes() u64 {
	$if macos {
		return cxstore.sync_count_full()
	} $else {
		return cxstore.sync_count_fsync()
	}
}

fn test_a_background_pass_flushes_only_the_logs_that_changed() {
	$if windows {
		return
	}
	caps_set_all()
	root := bfc_root('changed')
	defer {
		os.rmdir_all(root) or {}
	}
	// an interval the test never reaches: every pass below is the test's own
	h := store_stdlib_builtin('store-open-opts', [cx.mk_string('file://${root}'),
		cx.mk_map([sw_kv('durability', cx.mk_string('background')),
			sw_kv('flush-interval-ms', cx.mk_string('10000'))])]) or { panic('open') }
	assert !is_err_value(h), 'open at background: ${render_canonical(h)}'
	mut ms := store_for_guard(h) or { panic('no store') }
	mut f := ms.bg_flush
	assert f != unsafe { nil }, 'a background store runs no flusher'
	bfc_put(h, 0) // creates the log and the manifest
	// a seal's records: the store holds its manifest open from the first one
	// (a manifest append flushes itself, `full`, at background — one a job)
	mp := os.join_path(root, cxpack_manifest)
	store_lock_enter(mut ms)
	ms.manifest_log.append_string(mp, cxpack_wal_mark(0, 0), true) or { panic(err) }
	store_lock_exit(mut ms)
	assert ms.manifest_log.flush_sig() != '', 'the manifest is not held open after an append'
	store_bg_flush_once(mut ms, mut f)
	ok0, n0 := store_bg_flush_state(mut ms)
	assert ok0, 'the first pass left bytes unflushed'

	// one put appends to the pack's active log alone: its pass is one flush
	g0 := bfc_flushes()
	bfc_put(h, 1)
	ok1, _ := store_bg_flush_state(mut ms)
	assert !ok1, 'the put was flushed with no pass (interval 10000 ms)'
	assert bfc_flushes() == g0, 'a put at background made a device flush of its own'
	store_bg_flush_once(mut ms, mut f)
	g1 := bfc_flushes()
	ok2, n2 := store_bg_flush_state(mut ms)
	assert ok2 && n2 == n0 + 1, 'the pass after a put did not cover it (flushed ${ok2}, passes ${n2 - n0})'
	assert g1 - g0 == 1, 'a pass after one put made ${g1 - g0} device flushes: a log with no bytes past its last flush was flushed'

	// a pass with nothing new makes none
	store_bg_flush_once(mut ms, mut f)
	_, n3 := store_bg_flush_state(mut ms)
	assert bfc_flushes() == g1 && n3 == n2, 'a pass with no new bytes made a device flush'

	// bytes in another log are that log's flush: the manifest's alone, then
	// both logs' in one pass
	store_lock_enter(mut ms)
	ms.manifest_log.append_string(mp, cxpack_wal_mark(0, 0), true) or { panic(err) }
	store_lock_exit(mut ms)
	ok4, _ := store_bg_flush_state(mut ms)
	assert !ok4, 'bytes appended to the manifest read as covered by the last pass'
	g2 := bfc_flushes()
	store_bg_flush_once(mut ms, mut f)
	g3 := bfc_flushes()
	ok5, n5 := store_bg_flush_state(mut ms)
	assert ok5 && n5 == n3 + 1, 'the pass left the manifest\'s bytes uncovered'
	assert g3 - g2 == 1, 'a pass after a manifest append made ${g3 - g2} device flushes'
	bfc_put(h, 2)
	store_lock_enter(mut ms)
	ms.manifest_log.append_string(mp, cxpack_wal_mark(0, 0), true) or { panic(err) }
	store_lock_exit(mut ms)
	g4 := bfc_flushes()
	store_bg_flush_once(mut ms, mut f)
	g5 := bfc_flushes()
	ok6, n6 := store_bg_flush_state(mut ms)
	assert ok6 && n6 == n5 + 1, 'passes ${n6 - n5}'
	assert g5 - g4 == 2, 'a pass after a put and a manifest append made ${g5 - g4} device flushes'

	// the close's last flush covers what is owed and only that
	bfc_put(h, 3)
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
	assert bfc_flushes() - g5 >= 1, 'the close made no last flush'
	h2 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	assert !is_err_value(h2), 'reopen: ${render_canonical(h2)}'
	store_stdlib_builtin('store-close', [h2]) or { panic('close') }
}
