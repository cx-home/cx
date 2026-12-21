module store

import code { caps_set_all }
import cx
import cxstore
import encoding.hex
import os

// store_doc_load_where_174_diag_test.v — https://github.com/cx-home/cx-platform-store/issues/174 (WHERE,
// after C1): the load of a 12,000-child [index] allocates 22.04 MB through a file:// store against
// 10.79 MB on a bare ObjectSink. This splits the store's getter (StoreGraphGetter.get: the sink, the
// 64-hex page-cache key, the pack read, the page-cache fill): a cold load (the page cache emptied),
// a load with no cache fill (cold_nofill), a warm load (every object a cache hit), the object reads
// alone through the getter, and the hex keys alone. Census only: no bound. Lines also go to
// $CX_T174_OUT (a passing test hides stdout).

fn sdw_say(line string) {
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn sdw_mb(b u64) string {
	x := f64(b) / 1e6
	return '${x:.2f}'
}

fn test_where_the_store_getter_allocates_in_a_large_load_174() {
	$if !vgc ? {
		eprintln('load where 174: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	caps_set_all()
	n := 12000
	root := os.join_path(os.temp_dir(), 'cx_store_sdw174_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	mut ms := store_for_guard(h) or { panic('guard') }
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	ix := (cx.parse(sb.bytestr()) or { panic('parse') }).elements[0]
	address := (store_stdlib_builtin('store-put-doc', [h, ix]) or { panic('put') }).string_value()
	sdw_say('WHERE-174 n=${n} sink objects after put=${ms.obj_sink.len()} page cache=${ms.obj_cache.len} pack=${ms.obj_pack != unsafe { nil }} backend=${ms.obj_backend != none}')
	// cold: the page cache emptied
	ms.obj_cache = map[string][]u8{}
	gc_collect()
	mut a0 := gc_total_allocated()
	store_doc_node(ms, address) or { panic('load: ${err}') }
	a_cold := gc_total_allocated() - a0
	c_after := ms.obj_cache.len
	// warm: every object a page-cache hit
	gc_collect()
	a0 = gc_total_allocated()
	store_doc_node(ms, address) or { panic('load') }
	a_warm := gc_total_allocated() - a0
	// no fill: the page cache emptied, the load fills nothing
	ms.obj_cache = map[string][]u8{}
	gc_collect()
	cold_nofill_enter()
	a0 = gc_total_allocated()
	store_doc_node(ms, address) or { panic('load') }
	a_nofill := gc_total_allocated() - a0
	cold_nofill_exit()
	// the getter's object reads alone (no tree), cold and no fill, and the hex keys alone
	r := store_root(ms, address) or { panic('root') }
	g := store_graph_getter(ms)
	mut hs := [][]u8{}
	for k, _ in cxstore.mark_live(g, [r]) {
		hs << hex.decode(k) or { panic('hex') }
	}
	ms.obj_cache = map[string][]u8{}
	gc_collect()
	cold_nofill_enter()
	a0 = gc_total_allocated()
	for x in hs {
		g.get(x) or { panic('get') }
	}
	a_reads := gc_total_allocated() - a0
	cold_nofill_exit()
	a0 = gc_total_allocated()
	for x in hs {
		_ = x.hex()
	}
	a_hex := gc_total_allocated() - a0
	sdw_say('WHERE-174 n=${n} load cold ${sdw_mb(a_cold)} MB (page cache after ${c_after}) | warm ${sdw_mb(a_warm)} MB | no fill ${sdw_mb(a_nofill)} MB | getter reads of the ${hs.len} live objects (no fill) ${sdw_mb(a_reads)} MB | their hex keys ${sdw_mb(a_hex)} MB')
	store_stdlib_builtin('store-close', [h]) or {}
}
