// store_blob_source_test.v — cx-platform-net#22: the store as [?http-service]'s
// blob source (store_blob_source.v). The hook net's [immutable-content] reads
// through answers a stored blob's octets, not-found for a key it does not hold,
// holding-without-reading for a 304, and an INTEGRITY error — never the bytes —
// for a blob that no longer rehashes to its key (store.md §6.1).
module store

import code { caps_set_all, is_err_value }
import crypto.sha256
import os

fn bs_blob() string {
	mut b := [u8(0x89), `P`, `N`, `G`, 0x00, 0xff, 0xfe]
	for i in 0 .. 1000 {
		b << u8(i % 251)
	}
	return b.bytestr()
}

fn test_blob_source_reads_a_mem_store() {
	caps_set_all()
	st := store_stdlib_builtin('store-open', [store_str('mem://blob-source-1')]) or {
		panic('store-open')
	}
	assert !is_err_value(st)
	store_blob_source_check(st) or { panic('a mem:// handle is a source: ${err}') }
	raw := bs_blob()
	put := store_stdlib_builtin('store-put-blob', [st, code.bytes_node(raw.bytes())]) or {
		panic('put-blob')
	}
	key := store_blob_octets(put)
	assert key == 'sha2-256:${sha256.sum256(raw.bytes()).hex()}'
	got := store_blob_source_read(st, key, true) or { panic('read: ${err}') }
	assert got.found
	assert got.bytes == raw
	held := store_blob_source_read(st, key, false) or { panic('held: ${err}') }
	assert held.found
	assert held.bytes == ''
	absent := 'sha2-256:' + '0'.repeat(64)
	none_ := store_blob_source_read(st, absent, true) or { panic('absent: ${err}') }
	assert !none_.found
	none2 := store_blob_source_read(st, absent, false) or { panic('absent: ${err}') }
	assert !none2.found
	// a key that is not a content address is the store's own refusal
	if _ := store_blob_source_read(st, 'not-a-key', true) {
		assert false, 'a malformed key was read'
	}
}

fn test_blob_source_refuses_what_is_not_an_open_store() {
	store_blob_source_check(store_str('mem://x')) or {
		assert err.msg().contains('E_OPERAND_KIND'), err.msg()
		return
	}
	assert false, 'a string was accepted as a store'
}

fn test_blob_source_refuses_a_blob_that_no_longer_rehashes() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx-blob-source-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	st := store_stdlib_builtin('store-open', [store_str('file://${dir}')]) or {
		panic('store-open')
	}
	assert !is_err_value(st), '${st}'
	raw := bs_blob()
	key := store_blob_octets(store_stdlib_builtin('store-put-blob', [st, code.bytes_node(raw.bytes())]) or {
		panic('put-blob')
	})
	other := store_blob_octets(store_stdlib_builtin('store-put-blob', [st, code.bytes_node((raw + 'x').bytes())]) or {
		panic('put-blob 2')
	})
	assert key != other
	ms, _, ok := store_get_open(st)
	assert ok
	// tamper with what the key resolves to, in whichever model the backend
	// keeps: the object graph (the key's root now names another blob's
	// object) or the flat docs map (the key's octets changed in place)
	mut m := unsafe { ms }
	if store_objgraph_active(ms) {
		m.obj_roots[key] = m.obj_roots[other] or { panic('no root for the second blob') }
	} else {
		m.docs[key] = raw + 'x'
	}
	if r := store_blob_source_read(st, key, true) {
		assert false, 'a tampered blob was served (${r.bytes.len} bytes)'
	} else {
		assert err.msg().contains('INTEGRITY'), err.msg()
	}
}
