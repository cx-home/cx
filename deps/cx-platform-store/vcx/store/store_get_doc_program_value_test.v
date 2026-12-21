module store

import code { caps_set_all, new_env, nodes_equal }
import cx
import os

// cx-platform-store#36 (store.md §6.1): a program's get-doc (the env chain,
// the program's door) answers the document on the program's value model, so
// a document holding lists reads back `=` to the document put, on mem:// and
// file://, and after a reopen; the V surface keeps the data form.

fn gv_arr(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  '__cx_arr__'
		items: items
	})
}

fn gv_seq(items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  code.seq_marker_name
		items: items
	})
}

fn gv_docs() []cx.Node {
	i := fn (n int) cx.Node {
		return cx.mk_int(i64(n))
	}
	return [
		cx.mk_map([sw_kv('rows', gv_arr([i(1), i(2), i(3)]))]),
		cx.mk_map([sw_kv('rows', gv_seq([cx.mk_map([sw_kv('id', i(1))]),
			cx.mk_map([sw_kv('id', i(2))])]))]),
		cx.mk_map([sw_kv('a', gv_arr([gv_arr([i(1), i(2)]), gv_arr([i(3)])])),
			sw_kv('b', gv_seq([gv_arr([i(4)]), i(5)]))]),
	]
}

fn gv_get(h cx.Node, addr string) cx.Node {
	mut env := new_env()
	return store_stdlib_builtin_env('store-get-doc', [h, cx.mk_string(addr)], mut env) or {
		panic('get-doc')
	}
}

fn test_a_programs_get_doc_of_a_document_holding_lists_is_equal_to_it() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_gv_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	for url in ['mem://', 'file://${root}'] {
		h := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
		mut addrs := []string{}
		for d in gv_docs() {
			r := store_stdlib_builtin('store-put-doc', [h, d]) or { panic('put') }
			addrs << r.string_value()
		}
		for k, d in gv_docs() {
			assert nodes_equal(gv_get(h, addrs[k]), d), '${url} doc ${k}: get-doc is not = to the document put'
		}
		// the V surface answers the data form, as before: an array is the data
		// model's cx.ArrayNode (since cx-examples#249 the program's array value is
		// that same node, so = cannot tell the two forms apart for an array), and a
		// sequence stays the data form's, which no program list equals
		raw := store_stdlib_builtin('store-get-doc', [h, cx.mk_string(addrs[0])]) or { panic('get') }
		raw_rows := raw.map_get('rows') or { panic('rows') }
		assert raw_rows.is_array_node(), '${url}: the V surface array is not the data form'
		raw_seq := store_stdlib_builtin('store-get-doc', [h, cx.mk_string(addrs[1])]) or { panic('get') }
		assert !nodes_equal(raw_seq, gv_docs()[1]), '${url}: the V surface sequence is not the data form'
		store_stdlib_builtin('store-close', [h]) or {}
		if url.starts_with('file://') {
			h2 := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('reopen') }
			for k, d in gv_docs() {
				assert nodes_equal(gv_get(h2, addrs[k]), d), 'after a reopen doc ${k}: get-doc is not = to the document put'
			}
			store_stdlib_builtin('store-close', [h2]) or {}
		}
	}
}
