module store

import os
import code { render_canonical }
import cx

// A ref advanced again (store_ref_advance_local: the store wire's refs-set,
// the profile op's refs-set) overwrites an existing key's root. The flush's
// delta wrote a record only for NEW keys, so the second advance reached the
// disk only when a refs checkpoint happened to encode it: a reopen before
// that read the old root, after refs-set had answered success.

fn rad_put(mut ms MemStore, n int) []u8 {
	doc := cx.parse('[entry [n ${n}]]') or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
	return store_root(ms, h) or { panic('root') }
}

fn rad_reopen(root string) &MemStore {
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
	store_cxpack_load(mut ms) or { panic('reopen: ${err.msg()}') }
	return ms
}

fn test_a_second_ref_advance_survives_the_reopen() {
	root := os.join_path(os.temp_dir(), 'cx_store_refadv_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
	a := rad_put(mut ms, 1)
	b := rad_put(mut ms, 2)
	c := rad_put(mut ms, 3)
	store_ref_advance_local(mut ms, 'ref/main', a)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	store_ref_advance_local(mut ms, 'ref/main', b)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	mut r1 := rad_reopen(root)
	assert store_root(r1, 'ref/main') or { []u8{} } == b, 'the second advance is durable (hot key)'
	// past a checkpoint the ref is a cold key: its advance is an override
	store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
	store_ref_advance_local(mut ms, 'ref/main', c)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	mut r2 := rad_reopen(root)
	assert store_root(r2, 'ref/main') or { []u8{} } == c, 'the advance of a checkpointed ref is durable'
	assert store_root_keys(r2) == store_root_keys(ms), 'the advance keeps the ref in its place'
	// and back to an older root, twice in one flush
	store_ref_advance_local(mut ms, 'ref/main', a)
	store_ref_advance_local(mut ms, 'ref/main', b)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	mut r3 := rad_reopen(root)
	assert store_root(r3, 'ref/main') or { []u8{} } == b
}
