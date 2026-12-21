module store

import code { caps_set_all, err_code_of, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#35 (store.md §6.1: `put-*` return the address of the
// document given, and `get-doc` re-verifies it): a document holding a shaped
// record list (cx-core-data's columns: its element holds no items of its own
// and reads its records through Node.element()) is stored with every record —
// the text put-doc keeps is the one its address is taken of — and reads back
// whole at that address, on mem:// and on file://, in the same process and
// after a reopen. 65,536 is cx-core-data's chunk_rows_max: a list of that
// many rows or more stored '{rows: ()}' under the full list's address.

fn sl_list(n int, name string) cx.Node {
	mut chunks := []&cx.Chunk{}
	mut at := 0
	for at < n {
		k := if n - at < cx.chunk_rows_max { n - at } else { cx.chunk_rows_max }
		mut ids := []i64{cap: k}
		mut gs := []i64{cap: k}
		mut vs := []i64{cap: k}
		for i in at .. at + k {
			ids << i64(i)
			gs << i64(i % 211)
			vs << i64(i) * 7 + 3
		}
		chunks << cx.chunk_over(['id', 'g', 'v'], [cx.column_of_ints(ids), cx.column_of_ints(gs),
			cx.column_of_ints(vs)], k) or { panic('chunk') }
		at += k
	}
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}

fn sl_doc(n int, name string) cx.Node {
	return cx.mk_map([sw_kv('rows', sl_list(n, name))])
}

fn sl_open(url string) cx.Node {
	return store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open ${url}') }
}

fn sl_text(h cx.Node, addr string) string {
	r := store_stdlib_builtin('store-get-doc-text', [h, cx.mk_string(addr)]) or {
		panic('get-doc-text')
	}
	assert !is_err_value(r), 'get-doc-text ${addr}: ${err_code_of(r)}'
	return r.string_value()
}

// the document read back by get-doc: refused (CXER1120) when the stored text
// does not rehash to its address
fn sl_get(h cx.Node, addr string) cx.Node {
	r := store_stdlib_builtin('store-get-doc', [h, cx.mk_string(addr)]) or { panic('get-doc') }
	assert !is_err_value(r), 'get-doc ${addr}: ${err_code_of(r)}'
	return r
}

fn sl_check(h cx.Node, addr string, want string, n int, tag string) {
	got := sl_text(h, addr)
	assert got.len == want.len && got == want, '${tag}: the stored text is not the document (${got.len} vs ${want.len} bytes: ${got#[..40]})'
	assert got != '{rows: ()}', '${tag}: a non-empty shaped list stored as ()'
	d := sl_get(h, addr)
	assert render_canonical(d) == want, '${tag}: get-doc answered another document'
	assert (cx.cx_text_hash(got) or { '' }) == addr, '${tag}: the text does not hash to the address put-doc answered'
	assert want.count('{id: ') == n, '${tag}: the rendered document lost rows'
}

fn test_a_shaped_record_list_is_stored_whole_on_mem() {
	caps_set_all()
	for c in [[3, 0], [cx.chunk_rows_max - 1, 0], [cx.chunk_rows_max, 0], [cx.chunk_rows_max + 1, 0],
		[cx.chunk_rows_max, 1], [cx.chunk_rows_max + 1, 1]] {
		n := c[0]
		// the evaluator's array (`[…]`) and sequence (`(…)`) markers
		name := if c[1] == 0 { '__cx_arr__' } else { '__cx_seq__' }
		doc := sl_doc(n, name)
		want := render_canonical(doc)
		h := sl_open('mem://')
		r := store_stdlib_builtin('store-put-doc', [h, doc]) or { panic('put') }
		assert !is_err_value(r), 'put-doc ${n}: ${err_code_of(r)}'
		addr := r.string_value()
		assert addr == (cx.cx_text_hash(want) or { '' }), '${n}: put-doc answered another address than the document\'s'
		sl_check(h, addr, want, n, 'mem ${name} ${n}')
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

fn test_a_shaped_record_list_is_stored_whole_on_file_and_after_a_reopen() {
	caps_set_all()
	for n in [3, cx.chunk_rows_max, cx.chunk_rows_max + 1, 1000000] {
		root := os.join_path(os.temp_dir(), 'cx_store_sl_${n}_${os.getpid()}')
		os.rmdir_all(root) or {}
		defer {
			os.rmdir_all(root) or {}
		}
		doc := sl_doc(n, '__cx_seq__')
		want := render_canonical(doc)
		h := sl_open('file://${root}')
		r := store_stdlib_builtin('store-put-doc', [h, doc]) or { panic('put') }
		assert !is_err_value(r), 'put-doc ${n}: ${err_code_of(r)}'
		addr := r.string_value()
		assert addr == (cx.cx_text_hash(want) or { '' }), '${n}: put-doc answered another address than the document\'s'
		sl_check(h, addr, want, n, 'file ${n}')
		store_stdlib_builtin('store-close', [h]) or {}
		h2 := sl_open('file://${root}')
		sl_check(h2, addr, want, n, 'file ${n} after a reopen')
		store_stdlib_builtin('store-close', [h2]) or {}
	}
}
