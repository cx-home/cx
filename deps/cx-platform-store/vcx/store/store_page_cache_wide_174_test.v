module store

import code { caps_set_all }
import cx
import cxstore
import encoding.hex
import os

// store_page_cache_wide_174_test.v — https://github.com/cx-home/cx-platform-store/issues/174
// piece (2), the fill (judge design-store151aa 06:36, DECIDE-1 scan-resistance): one load
// wide enough to fill a large part of the page cache reads THROUGH it — a big one-shot get must
// not evict the hot set (the cache starts over at store_page_cache_max) nor pay for pages it
// will not read again. A narrow load still fills.

fn spw_index(tag string, n int) cx.Node {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="${tag}" count=${n}'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="${tag}/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	d := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	return d.elements[0]
}

fn spw_keys(ms &MemStore, address string) []string {
	r := store_root(ms, address) or { panic('root') }
	mut ks := []string{}
	for k, _ in cxstore.mark_live(store_graph_getter(ms), [r]) {
		ks << k
	}
	return ks
}

fn spw_cached(ms &MemStore, ks []string) int {
	mut c := 0
	for k in ks {
		if store_cache_key_own(hex.decode(k) or { []u8{} }) in ms.obj_cache {
			c++
		}
	}
	return c
}

fn test_a_wide_cold_load_does_not_evict_a_hot_doc_nor_fill_the_page_cache_174() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_spw174_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	mut ms := store_for_guard(h) or { panic('guard') }
	hot := (store_stdlib_builtin('store-put-doc', [h, spw_index('hot', 8)]) or { panic('put hot') }).string_value()
	big := (store_stdlib_builtin('store-put-doc', [h, spw_index('big', 12000)]) or { panic('put big') }).string_value()
	hot_keys := spw_keys(ms, hot)
	big_keys := spw_keys(ms, big)
	// a narrow load fills: the hot doc's objects are all paged in
	ms.obj_cache = map[string][]u8{}
	store_doc_node(ms, hot) or { panic('hot load: ${err}') }
	assert spw_cached(ms, hot_keys) == hot_keys.len, 'a narrow load fills the page cache'
	// the cache near its bound with other pages (a serving store's hot set)
	for i in 0 .. store_page_cache_max - hot_keys.len - 1000 {
		ms.obj_cache[hex.encode([u8(i >> 24), u8(i >> 16), u8(i >> 8), u8(i)])] = []u8{}
	}
	assert spw_cached(ms, hot_keys) == hot_keys.len
	// the wide cold load: pages its 12,000 children through, keeps none of them
	n0 := ms.obj_cache.len
	gc_collect()
	a0 := gc_total_allocated()
	store_doc_node(ms, big) or { panic('big load: ${err}') }
	a_fill := gc_total_allocated() - a0
	big_kept := spw_cached(ms, big_keys)
	println('WIDE-174 big objects=${big_keys.len} kept=${big_kept} cache ${n0} -> ${ms.obj_cache.len} hot ${spw_cached(ms, hot_keys)}/${hot_keys.len}')
	assert spw_cached(ms, hot_keys) == hot_keys.len, 'the hot doc stays cached across a wide cold load (cache ${n0} -> ${ms.obj_cache.len})'
	assert big_kept * 20 < big_keys.len, 'a wide load keeps ${big_kept} of its ${big_keys.len} pages'
	// and it allocates no more than the same load with the fill off (the fill's keys + map growth)
	$if vgc ? {
		ms.obj_cache = map[string][]u8{}
		gc_collect()
		cold_nofill_enter()
		a1 := gc_total_allocated()
		store_doc_node(ms, big) or { panic('big load nofill: ${err}') }
		a_nofill := gc_total_allocated() - a1
		cold_nofill_exit()
		println('WIDE-174 big load ${a_fill} B, no-fill ${a_nofill} B')
		assert f64(a_fill) <= 1.02 * f64(a_nofill), 'the wide load allocates ${a_fill} B, ${a_nofill} B with no fill'
	}
	// admit on second sight (option (c), store-write46 08:28): a wide seq read again is no
	// one-shot scan — its repeat fills, so a repeated get is warm from its second read
	ms.obj_cache = map[string][]u8{}
	store_doc_node(ms, big) or { panic('big load again: ${err}') }
	again := spw_cached(ms, big_keys)
	println('WIDE-174 big again kept=${again} of ${big_keys.len}')
	assert again == big_keys.len, 'a wide seq read a second time fills (kept ${again} of ${big_keys.len})'
	store_stdlib_builtin('store-close', [h]) or {}
}
