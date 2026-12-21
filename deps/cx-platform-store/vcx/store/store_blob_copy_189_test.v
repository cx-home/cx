// https://github.com/cx-home/cx-platform-store/issues/189 (the judge's code read, RULED fix shape):
// store_get_blob_local hands its caller bytes the caller owns — a copy, with a NUL after it — so a
// held result is not changed by a later write to the bytes the store keeps. Only the journal-run
// callers read the store's own bytes, through store_get_blob_local_view. One test per caller class
// that keeps the copy: the getter itself (the computation admission check parses its result), the
// store-get-blob verb (its result becomes a cx value), the blob source (BlobFetch.bytes leaves the
// store) and the migrate (the destination keeps what it was handed).
module store

import code { caps_set_all, is_err_value }
import cx

const bc189_text = 'the blob a caller holds: ' + 'abcdefghij'.repeat(100)

struct Bc189Put {
	st  cx.Node
	ms  &MemStore = unsafe { nil }
	key string
	hx  string // the store's object that holds the blob's bytes
}

fn bc189_put(url string) Bc189Put {
	caps_set_all()
	st := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(st), 'open ${url}'
	mut ms := store_for_guard(st) or { panic('no store behind ${url}') }
	// the sink keeps a put string's own bytes, so the store is handed a copy of its own to
	// write over (not the const the tests compare with)
	key := store_put_blob_local(mut ms, bc189_text.clone()) or { panic('put-blob: ${err}') }
	root := store_root(ms, key) or { panic('no root for ${key}') }
	hx := root.hex()
	assert ms.obj_sink.has_hex(hx), 'the blob is not in the store sink'
	return Bc189Put{
		st:  st
		ms:  ms
		key: key
		hx:  hx
	}
}

// bc189_overwrite — a later write over the bytes the store keeps for the blob (every byte of the
// object becomes `#`): whatever a caller was handed before must not change with it
fn bc189_overwrite(p Bc189Put) {
	obj := p.ms.obj_sink.get_hex(p.hx) or { panic('object gone') }
	unsafe {
		mut b := &u8(obj.data)
		for i in 0 .. obj.len {
			b[i] = `#`
		}
	}
}

fn bc189_nul_after(s string) bool {
	return unsafe { s.str[s.len] } == 0
}

fn test_the_blob_getter_result_is_not_changed_by_a_later_write_189() {
	p := bc189_put('mem://bc189-getter')
	raw := store_get_blob_local(p.ms, p.key) or { panic('get: ${err}') }
	assert raw == bc189_text
	bc189_overwrite(p)
	assert raw == bc189_text, 'the held getter result changed with the store bytes (computation parses this result)'
	assert bc189_nul_after(raw), 'no NUL after the getter result'
}

fn test_the_store_get_blob_value_is_not_changed_by_a_later_write_189() {
	p := bc189_put('mem://bc189-verb')
	v := store_stdlib_builtin_inner('store-get-blob', [p.st, store_str(p.key)]) or {
		panic('store-get-blob: ${err}')
	}
	assert !is_err_value(v)
	got := store_blob_octets(v)
	assert got == bc189_text
	bc189_overwrite(p)
	again := store_blob_octets(v)
	assert again == bc189_text, 'the held cx value changed with the store bytes'
	assert bc189_nul_after(again), 'no NUL after the cx value string'
}

fn test_the_blob_source_bytes_are_not_changed_by_a_later_write_189() {
	p := bc189_put('mem://bc189-source')
	got := store_blob_source_read(p.st, p.key, true) or { panic('read: ${err}') }
	assert got.found
	assert got.bytes == bc189_text
	bc189_overwrite(p)
	assert got.bytes == bc189_text, 'the BlobFetch bytes changed with the store bytes'
}

fn test_a_migrated_blob_is_not_changed_by_a_later_write_to_its_source_189() {
	p := bc189_put('mem://bc189-mig-src')
	// a mem:// destination keeps the bytes its put is handed as they are
	dst := store_open_impl('mem://bc189-mig-dst', '', '', false, true, map[string]string{})
	assert !is_err_value(dst), 'open mem://bc189-mig-dst'
	store_stdlib_builtin_inner('store-migrate', [p.st, dst]) or { panic('migrate: ${err}') }
	bc189_overwrite(p)
	got := store_stdlib_builtin_inner('store-get-blob', [dst, store_str(p.key)]) or {
		panic('get on dest: ${err}')
	}
	assert !is_err_value(got), 'the destination blob refuses after a write to its source'
	assert store_blob_octets(got) == bc189_text, 'the destination blob changed with its source'
}
