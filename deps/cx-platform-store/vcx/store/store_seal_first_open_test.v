module store

import code { caps_set_all }
import cx
import os

// store_seal_first_open_test.v — cx-platform-store#33: a store killed during
// its FIRST log seal (store.md §10.1, "The active log seals off the commit
// path"): the rotation renamed the full log to `.cxpack-sealing` and created a
// fresh, header-only active log; no segment exists yet and the manifest is the
// empty one the first flush wrote. "A kill at any point leaves the sealing log
// on disk until the adoption removes it. An open replays it before the active
// log ... and finishes the seal before the store takes writes": the reopen
// holds every acknowledged document, and the seal is finished.

fn sfo_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn sfo_open(dir string) cx.Node {
	caps_set_all()
	return store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
}

fn sfo_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn test_a_store_killed_during_its_first_seal_reopens_with_every_document() {
	dir := os.join_path(os.temp_dir(), 'cx_seal_first_open_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	h := sfo_open(dir)
	mut hashes := []string{}
	mut texts := []string{}
	for i in 0 .. 4 {
		t := '[doc n=${i} [v "value ${i}"]]'
		r := sfo_call('store-put-doc-text', [h, store_str(t)])
		hashes << cx.scalar_value_str_public(r.scalar_node().value)
		texts << (store_doc_text(sfo_ms(h), hashes.last()) or { panic('read') })
	}
	sfo_call('store-set-alias', [h, store_str('tag'), store_str(hashes[2])])
	sfo_call('store-close', [h])
	mut segs := 0
	for e in os.ls(dir) or { []string{} } {
		if cxpack_seg_index(e) >= 0 {
			segs++
		}
	}
	assert segs == 0, 'no segment before the first seal'
	// the rotation: the full log is the sealing log, a fresh log holds its header only
	active := os.join_path(dir, '.cxpack-active')
	sealing := os.join_path(dir, '.cxpack-sealing')
	os.mv(active, sealing) or { panic('rotate') }
	mut hdr := 'CXPKLOG4'.bytes()
	hdr << [u8(1), 2, 3, 4, 5, 6, 7, 8]
	os.write_file_array(active, hdr) or { panic('fresh log') }

	h2 := sfo_open(dir)
	ms2 := sfo_ms(h2)
	assert store_root_count(ms2) == 4, 'every acknowledged document reopens (${store_root_count(ms2)})'
	for i, x in hashes {
		assert (store_doc_text(ms2, x) or { '' }) == texts[i]
	}
	assert (store_alias(ms2, 'tag') or { '' }) == hashes[2]
	assert !os.exists(sealing), 'the open finished the seal'
	mut segs2 := 0
	for e in os.ls(dir) or { []string{} } {
		if cxpack_seg_index(e) >= 0 {
			segs2++
		}
	}
	assert segs2 == 1, 'the seal wrote its segment'
	sfo_call('store-close', [h2])
	h3 := sfo_open(dir)
	assert store_root_count(sfo_ms(h3)) == 4
	sfo_call('store-close', [h3])
}
