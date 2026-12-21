module store

// cx-platform-store#26: a commit lists its directory once, not at every
// commit. A lineage seal's publish and a columnar commit's adopt each listed
// the store's directory to find the files nothing names any more; the listing
// grows with the part count (a 10,000,000-row w26 on box-2, calls of 10,000:
// 40 of the committing thread's 900 samples in the store are the two os.ls
// calls). The files a commit stops naming are known by name — the segments or
// levels of the stack it replaces and the files it wrote itself — so they go
// by name; the directory is listed at the first commit after an open (what a
// kill left) and after a publish that failed. lin_lists / col_lists count the
// listings.
import code { caps_set_all }
import cx
import os

fn cl26_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn cl26_ms(n cx.Node) &MemStore {
	ms, _, ok := store_get_open(n)
	assert ok
	return ms
}

fn cl26_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in from .. from + n {
		d := cx.parse('[order id="${i}" [total ${i}]]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('orders/${i}')
	}
	r := cl26_call('store-put-docs', [h, store_seq(docs), cx.mk_map([sw_kv('aliases', store_seq(names))])])
	assert !(r.is_element() && r.element().name == 'err'), 'put-docs refused: ${r}'
}

fn cl26_segments(dir string, prefix string) []string {
	mut out := []string{}
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(prefix) && !e.contains('.tmp') {
			out << e
		}
	}
	out.sort()
	return out
}

fn test_a_lineage_publish_lists_its_directory_once_26() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_commit_list_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut ms := cl26_ms(h)
	assert ms.lineage_active && ms.lineage_path != ''
	cl26_put(h, 0, 50)
	store_lineage_seal(mut ms, ms.refs_crc, false)
	assert ms.lin_lists == 1, 'the first publish after an open listed its directory ${ms.lin_lists} times'
	ldir := os.dir(ms.lineage_path)
	prefix := store_lin_prefix(ms)
	// publishes until one stops naming a segment (a merge replaced it): none
	// lists the directory, and the segment still goes to the worker, by name
	sw0 := ms.lin_sweeps
	mut b := 1
	for ms.lin_sweeps == sw0 {
		assert b < 40, 'no publish dropped a segment in ${b} batches'
		cl26_put(h, b * 50, 50)
		store_lineage_seal(mut ms, ms.refs_crc, false)
		b++
	}
	assert ms.lin_lists == 1, 'a later publish listed its directory (${ms.lin_lists} listings)'
	assert ms.lin_sweep_paths.len > 0
	for q in ms.lin_sweep_paths {
		assert os.base(q).starts_with(prefix) && os.base(q) !in ms.lin_cold.names
	}
	store_lineage_sweep_join(mut ms)
	for e in cl26_segments(ldir, prefix) {
		assert e in ms.lin_cold.names, 'a segment the sidecar does not name outlives the joined sweep: ${e}'
	}
	for n in ms.lin_cold.names {
		assert os.exists(os.join_path(ldir, n)), 'the sweep removed a named segment: ${n}'
	}
	// what a kill left is found by the first publish after the next open
	cl26_call('store-close', [h])
	stale := prefix + '90000001'
	os.write_file(os.join_path(ldir, stale), 'a segment a kill left') or { panic(err) }
	h2 := store_open_impl('document+file://${dir}', '', '', false, true, map[string]string{})
	mut ms2 := cl26_ms(h2)
	cl26_put(h2, b * 50, 50)
	store_lineage_seal(mut ms2, ms2.refs_crc, false)
	assert ms2.lin_lists == 1
	store_lineage_sweep_join(mut ms2)
	assert !os.exists(os.join_path(ldir, stale)), 'the first publish after an open left a file no sidecar names'
	mut got := 0
	for i in 0 .. (b + 1) * 50 {
		k := cl26_call('store-get-alias', [h2, cx.mk_string('orders/${i}')])
		if k.is_scalar_node() && k.string_value() != '' {
			got++
		}
	}
	assert got == (b + 1) * 50
	cl26_call('store-close', [h2])
}

// Gated on -d cxstore_columnar like store_columnar_test.v.
fn test_a_columnar_commit_lists_its_directory_once_26() {
	$if cxstore_columnar ? {
		path := os.join_path(os.temp_dir(), 'cxcol_cl26_${os.getpid()}.parquet')
		dir := os.dir(path)
		base := os.base(path)
		rm := fn [dir, base] () {
			for e in os.ls(dir) or { []string{} } {
				if e == base || e.starts_with(base + '.') {
					os.rm(os.join_path(dir, e)) or {}
				}
			}
		}
		rm()
		defer {
			rm()
		}
		h := store_columnar_open('document+file://${path}', path, 'parquet', 'zstd', false, '')
		assert !(h.is_element() && h.element().name == 'err'), 'open: ${h}'
		mut ms := cl26_ms(h)
		cl26_put(h, 0, 200)
		assert ms.col_lists == 1, 'the first commit after an open listed its directory ${ms.col_lists} times'
		mut depth := ms.cold.levels.len
		mut merged := false
		for b in 1 .. 16 {
			cl26_put(h, b * 200, 200)
			if ms.col.merge != unsafe { nil } {
				store_columnar_merge_wait(ms)
			}
			if ms.cold.levels.len <= depth {
				merged = true
			}
			depth = ms.cold.levels.len
		}
		assert merged, 'no commit merged its levels in 16 batches'
		cl26_put(h, 16 * 200, 200)
		assert ms.col_lists == 1, 'a later commit listed its directory (${ms.col_lists} listings)'
		// every level file a merge replaced went by name
		for e in os.ls(dir) or { []string{} } {
			k := store_columnar_file_kind(base, e)
			if k == 'level' || k == 'tmp' {
				assert e in ms.cold.names || store_columnar_merge_owns(ms, e), 'a level no manifest names stands: ${e}'
			}
		}
		for i in [0, 1700, 17 * 200 - 1] {
			k := cl26_call('store-get-alias', [h, cx.mk_string('orders/${i}')])
			assert k.is_scalar_node() && k.string_value() != '', 'row ${i} does not read'
		}
		cl26_call('store-close', [h])
	}
}
