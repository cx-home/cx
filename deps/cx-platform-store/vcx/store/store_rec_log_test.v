module store

import code { caps_set_all }
import cx
import cxstore
import os

// cx-platform-store#31 (store.md §10.1 W1-DUR; §8 "Writes"): a single-document
// mutation on a `document+file://` store or a local columnar table appends its
// record to the store's log (the index log, the delta log) BEFORE the op
// answers, and the store is power-loss durable by default — so each commit's
// append is flushed at the commit's level (full: F_FULLFSYNC on macOS, fsync
// elsewhere; barrier; none: no device flush), on one descriptor held across
// appends (no open, close or existence check per op).

fn rl_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_reclog_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn rl_store(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

// the device flushes made since (f0, b0, s0): F_FULLFSYNC, F_BARRIERFSYNC, fsync
fn rl_flushes(f0 u64, b0 u64, s0 u64) (u64, u64, u64) {
	return cxstore.sync_count_full() - f0, cxstore.sync_count_barrier() - b0,
		cxstore.sync_count_fsync() - s0
}

fn rl_put(h cx.Node, i int, level string) {
	d := cx.parse('[order id="o-${i}" [customer "c-${i}"] [total "${i}.00"]]') or { panic(err) }
	r := if level == '' {
		store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { panic('put') }
	} else {
		store_stdlib_builtin('store-put-doc', [h, d.elements[0],
			cx.mk_map([sw_kv('durability', cx.mk_string(level))])]) or { panic('put') }
	}
	assert !(r.is_element() && r.element().name == 'err'), 'put ${i}: ${r}'
}

fn rl_open(url string, level string) cx.Node {
	if level == '' {
		return store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
	}
	return store_stdlib_builtin('store-open-opts', [cx.mk_string(url),
		cx.mk_map([sw_kv('durability', cx.mk_string(level))])]) or { panic('open') }
}

fn test_a_document_file_store_flushes_each_commit_on_one_held_descriptor() {
	caps_set_all()
	root := rl_root('file')
	defer {
		os.rmdir_all(root) or {}
	}
	h := rl_open('document+file://${root}', '')
	mut ms := rl_store(h)
	assert ms.backend == 'file', 'document+file:// is the file document store (${ms.backend})'
	rl_put(h, 0, '') // the first put creates the log
	f0, b0, s0 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
	n := 100
	for i in 1 .. n + 1 {
		rl_put(h, i, '')
	}
	f, b, s := rl_flushes(f0, b0, s0)
	$if macos {
		assert f >= u64(n), 'every default commit is an F_FULLFSYNC: ${f} for ${n} puts'
		assert b == 0
	} $else {
		assert s >= u64(n), 'every default commit flushes: ${s} for ${n} puts'
	}
	_ = s
	assert ms.rec_log.opens == 1, 'the index log is opened once, not per put (${ms.rec_log.opens})'
	assert ms.rec_log.syncs == u64(n + 1), 'one flush on the held descriptor per commit (${ms.rec_log.syncs})'
	// a commit naming none makes no device flush; one naming barrier makes a barrier
	f1, b1, s1 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
	rl_put(h, n + 1, 'none')
	g, c, t := rl_flushes(f1, b1, s1)
	assert g == 0 && c == 0 && t == 0, 'a none commit flushes nothing: ${g} ${c} ${t}'
	rl_put(h, n + 2, 'barrier')
	g2, c2, t2 := rl_flushes(f1, b1, s1)
	$if macos {
		assert c2 == 1 && g2 == 0, 'the barrier commit: ${c2} barrier, ${g2} full'
	} $else {
		assert t2 == 1
	}
	_ = t2
	store_stdlib_builtin('store-close', [h]) or {}
	assert ms.rec_log.fd_now() == -1, 'the close releases the held log'
	h2 := rl_open('document+file://${root}', '')
	l := store_stdlib_builtin('store-list-docs', [h2]) or { panic('list') }
	assert l.element().items.len == n + 3, 'every acknowledged put reads back (${l.element().items.len})'
	store_stdlib_builtin('store-close', [h2]) or {}
}

fn test_a_document_file_store_opened_none_flushes_no_commit() {
	caps_set_all()
	root := rl_root('none')
	defer {
		os.rmdir_all(root) or {}
	}
	h := rl_open('document+file://${root}', 'none')
	mut ms := rl_store(h)
	rl_put(h, 0, '')
	f0, b0, s0 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
	for i in 1 .. 21 {
		rl_put(h, i, '')
	}
	f, b, s := rl_flushes(f0, b0, s0)
	assert f == 0 && b == 0 && s == 0, 'a none store flushes nothing per commit: ${f} ${b} ${s}'
	assert ms.rec_log.opens == 1
	store_stdlib_builtin('store-close', [h]) or {}
}
