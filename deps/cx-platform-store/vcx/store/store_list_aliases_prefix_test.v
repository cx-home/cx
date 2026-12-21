module store

import code { caps_set_all, err_code_of, is_err_value, render_canonical }
import cx
import os

// cx-platform-store#22 (store.md §6.2 aliases): `list-aliases` takes
// `{prefix: P}` — the aliases whose name starts with P, the same bindings the
// full listing gives for them, sorted by name; on a store with a cold tier the
// prefix is a range of its sorted alias index. A prefix that is not a string
// refuses CXER0100.

fn lap_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_lap_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn lap_open(url string) cx.Node {
	h := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	return h
}

fn lap_put_alias(h cx.Node, name string, i int) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row sku="${name}" n="${i}"]')]) or {
		panic('put')
	}
	assert !is_err_value(r), render_canonical(r)
	hash := store_arg_str(r) or { panic('hash') }
	a := store_stdlib_builtin_inner('store-set-alias', [h, store_str(name), store_str(hash)]) or {
		panic('set-alias')
	}
	assert !is_err_value(a), render_canonical(a)
	return hash
}

// the [alias name= hash=] items of a listing, as name=hash lines
fn lap_list(h cx.Node, opts []cx.Node) []string {
	mut args := [h]
	args << opts
	r := store_stdlib_builtin('store-list-aliases', args) or { panic('list') }
	assert !is_err_value(r), render_canonical(r)
	mut out := []string{}
	for it in r.element().items {
		e := it.element()
		out << '${e.attr('name')}=${e.attr('hash')}'
	}
	return out
}

// sorted by alias name (a name=hash line sorts by its name, not the whole line: '=' sorts after '0')
fn lap_sort_by_name(mut lines []string) {
	lines.sort_with_compare(fn (a &string, b &string) int {
		return compare_strings((*a).all_before('='), (*b).all_before('='))
	})
}

fn lap_prefix(p string) cx.Node {
	return cx.mk_map([sw_kv('prefix', cx.mk_string(p))])
}

fn lap_check(h cx.Node, want map[string]string) {
	full := lap_list(h, [])
	for p in ['inventory/', 'orders/', 'inventory/sku-1', 'none/', ''] {
		got := lap_list(h, [lap_prefix(p)])
		mut exp := full.filter(it.starts_with(p))
		lap_sort_by_name(mut exp)
		assert got == exp, 'prefix "${p}": ${got.len} aliases, want ${exp.len}'
		for l in got {
			assert want[l.all_before('=')] == l.all_after('='), 'binding ${l}'
		}
	}
	assert lap_list(h, [lap_prefix('inventory/')]).len == 30
	assert lap_list(h, [lap_prefix('orders/')]).len == 20
	assert lap_list(h, [lap_prefix('none/')]).len == 0
	// a prefix that is not a string refuses
	bad := store_stdlib_builtin('store-list-aliases', [h, cx.mk_map([sw_kv('prefix', cx.mk_int(3))])]) or {
		panic('list')
	}
	assert is_err_value(bad) && err_code_of(bad).contains('CXER0100'), render_canonical(bad)
}

fn lap_fill(h cx.Node) map[string]string {
	mut want := map[string]string{}
	for i in 0 .. 30 {
		n := 'inventory/sku-${i}'
		want[n] = lap_put_alias(h, n, i)
	}
	for i in 0 .. 20 {
		n := 'orders/o-${i}'
		want[n] = lap_put_alias(h, n, 100 + i)
	}
	return want
}

fn test_list_aliases_by_prefix_on_a_hot_store() {
	caps_set_all()
	root := lap_root('hot')
	defer {
		os.rmdir_all(root) or {}
	}
	h := lap_open('file://${root}')
	want := lap_fill(h)
	lap_check(h, want)
	store_stdlib_builtin('store-close', [h]) or {}
}

fn test_list_aliases_by_prefix_on_a_cold_tier() {
	caps_set_all()
	root := lap_root('cold')
	defer {
		os.rmdir_all(root) or {}
	}
	h := lap_open('file://${root}')
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	assert ms.backend == 'cxpack', 'a file:// store is a cxpack store: ${ms.backend}'
	ms.refs_floor = 4
	mut want := lap_fill(h)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }, 'the refs checkpoint made a cold tier'
	// a cold alias moved by a hot write, and one deleted
	want['inventory/sku-3'] = lap_put_alias(h, 'inventory/sku-3', 999)
	d := store_stdlib_builtin_inner('store-delete-alias', [h, store_str('orders/o-7')]) or {
		panic('delete')
	}
	assert !is_err_value(d)
	want.delete('orders/o-7')
	want['orders/o-77'] = lap_put_alias(h, 'orders/o-77', 77)
	full := lap_list(h, [])
	assert full.len == 50, 'full listing: ${full.len}'
	got := lap_list(h, [lap_prefix('orders/')])
	mut exp := full.filter(it.starts_with('orders/'))
	lap_sort_by_name(mut exp)
	assert got == exp, 'cold+hot prefix: ${got} want ${exp}'
	assert !got.any(it.starts_with('orders/o-7=')), 'a deleted cold alias is not listed'
	inv := lap_list(h, [lap_prefix('inventory/sku-3')])
	assert inv.contains('inventory/sku-3=${want['inventory/sku-3']}'), 'the hot write wins: ${inv}'
	store_stdlib_builtin('store-close', [h]) or {}
	// after a reopen, from the images
	h2 := lap_open('file://${root}')
	got2 := lap_list(h2, [lap_prefix('orders/')])
	assert got2 == exp, 'after a reopen: ${got2}'
	store_stdlib_builtin('store-close', [h2]) or {}
}
