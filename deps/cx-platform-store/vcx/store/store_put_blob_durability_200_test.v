module store

import code { caps_set_all, err_code_of, is_err_value, render_canonical }
import cx
import cxstore
import os

// https://github.com/cx-home/cx-platform-store/issues/200 (part 3): put-blob takes the
// `durability` opt put-doc takes (store.md §10.1). A put at `none` makes no device flush,
// so scratch bytes (a staged run's spilled pages) do not wait on the device; a level that
// names nothing refuses CXER1100 before anything stages; with no opt the put flushes at
// the store's default.

fn pbd_blob(h cx.Node, raw string, level string) cx.Node {
	if level == '' {
		return store_stdlib_builtin('store-put-blob', [h, cx.mk_string(raw)]) or { panic('put') }
	}
	return store_stdlib_builtin('store-put-blob', [h, cx.mk_string(raw),
		cx.mk_map([sw_kv('durability', cx.mk_string(level))])]) or { panic('put') }
}

fn pbd_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_pbd_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn pbd_open(url string) cx.Node {
	return store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
}

// the device flushes made so far (F_FULLFSYNC + F_BARRIERFSYNC + fsync)
fn pbd_flushes() u64 {
	return cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
}

fn test_a_put_blob_at_durability_none_makes_no_device_flush_200() {
	caps_set_all()
	root := pbd_root('pb200')
	defer {
		os.rmdir_all(root) or {}
	}
	h := pbd_open('file://${root}/s')
	assert !is_err_value(h), render_canonical(h)
	body := 'x'.repeat(65400)
	// the store's first put creates its logs, and a new log's header is always flushed full
	// (store.md §10.1): the count starts after it
	first := pbd_blob(h, 'first ${body}', 'none')
	assert !is_err_value(first), render_canonical(first)
	f0 := pbd_flushes()
	mut keys := []string{}
	for i in 0 .. 20 {
		k := pbd_blob(h, '${i}${body}', 'none')
		assert !is_err_value(k), render_canonical(k)
		keys << (store_arg_str(k) or { '' })
	}
	f1 := pbd_flushes()
	eprintln('  pb200: 20 put-blob at none: ${f1 - f0} device flushes')
	assert f1 == f0, '20 put-blob calls at durability none made ${f1 - f0} device flushes'
	for i, k in keys {
		got := store_stdlib_builtin('store-get-blob', [h, cx.mk_string(k)]) or { panic('get') }
		assert store_blob_octets(got) == '${i}${body}', 'blob ${i} does not read back'
	}
	// the default (full) still flushes each put
	k := pbd_blob(h, 'default ${body}', '')
	assert !is_err_value(k), render_canonical(k)
	assert pbd_flushes() > f1, 'a put-blob with no opt made no device flush on a full store'
}

fn test_a_put_blob_naming_no_level_refuses_before_it_stages_200() {
	caps_set_all()
	root := pbd_root('pb200r')
	defer {
		os.rmdir_all(root) or {}
	}
	h := pbd_open('file://${root}/s')
	r := pbd_blob(h, 'never stored', 'mostly')
	assert is_err_value(r), 'durability "mostly" was accepted: ${render_canonical(r)}'
	assert err_code_of(r).contains('CXER1100'), render_canonical(r)
	// nothing staged: the bytes' address does not read
	addr := pbd_blob(pbd_open('mem://'), 'never stored', '')
	got := store_stdlib_builtin('store-get-blob', [h, addr]) or { panic('get') }
	assert is_err_value(got), 'a refused put-blob stored its bytes'
}
