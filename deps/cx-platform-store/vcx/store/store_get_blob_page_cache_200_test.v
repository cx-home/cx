module store

// cx-platform-store#200 T2: a `get-blob` read its object through StoreGraphGetter.get, whose pack
// read put the object's bytes in the page cache (store_page_cache_fill, bounded by 65,536 ENTRIES,
// not bytes) and then handed the caller a copy: every blob read stayed resident for the life of
// the handle, 60 reads of 65,400 B blobs held 3.9 MB (box-2, T1 read: the collector's marked heap
// 0 -> 4 MB over the reads). A caller's blob read keeps nothing in the page cache; the
// journal-run readers' view reads (store_get_blob_local_view) are unchanged.
// Red before the fix: the page cache gains about 65 KB a read.
import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

const gb200_n = 60
const gb200_line = 'record id=0000000 name=some-name-of-a-record updated_at=2026-12-13T00:00:00Z address=sha256:0123456789abcdef '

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

fn gb200_cached_bytes(ms &MemStore) int {
	mut n := 0
	for _, v in ms.obj_cache {
		n += v.len
	}
	return n
}

fn test_a_blob_read_keeps_nothing_in_the_page_cache_200() {
	$if windows {
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_gb200_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/store'
	h := store_stdlib_builtin('store-open', [store_str(url)]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	txt := gb200_line.repeat(600)
	mut hashes := []string{}
	for i in 0 .. gb200_n {
		r := store_stdlib_builtin('store-put-blob', [h, store_str('${i}${txt}')]) or {
			panic('put-blob')
		}
		assert !is_err_value(r), render_canonical(r)
		hashes << store_blob_octets(r)
	}
	store_stdlib_builtin('store-close', [h]) or {}
	// a fresh handle: every read goes to the pack, as the issue's program's reads did
	h2 := store_stdlib_builtin('store-open', [store_str(url)]) or { panic('reopen') }
	assert !is_err_value(h2), render_canonical(h2)
	id := store_handle_of(h2) or { panic('handle') }
	ms := store_lookup(id) or { panic('store') }
	b0 := gb200_cached_bytes(ms)
	mut got := 0
	for hs in hashes {
		r := store_stdlib_builtin('store-get-blob', [h2, store_str(hs)]) or {
			panic('get-blob')
		}
		assert !is_err_value(r), render_canonical(r)
		got += store_blob_octets(r).len
	}
	b1 := gb200_cached_bytes(ms)
	println('gb200: read ${got} B in ${gb200_n} blobs; page cache ${b0} B before the reads, ${b1} B after')
	assert got == gb200_n * txt.len + 110, 'read ${got} B'
	assert b1 - b0 <= 64 * 1024, 'the page cache kept ${b1 - b0} B after ${gb200_n} blob reads of ${txt.len} B'
	store_stdlib_builtin('store-close', [h2]) or {}
}
