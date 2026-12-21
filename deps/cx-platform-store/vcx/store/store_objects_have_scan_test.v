module store

import code {
	caps_set_all,
	is_err_value,
	render_canonical,
}
import cxstore
import os

// cx-platform-store#59 (single-writer put latency on the object wire): the
// daemon answers a client's `objects-have` (the dedup-on-wire probe every
// docs-put sends first) without listing the store directory. Every NEW object
// is a miss by definition, and the pack backend's refresh-on-miss
// (packs_get_fresh -> packs_stale -> discover_packs: exists + opendir + readdir
// + close) ran once per address — on box-2 (store 6e8f452d, native write arm,
// durability background) ~36 % of the daemon's request-handling samples of a
// write-1 run. cx-platform-store#16 took the same scan off the put path
// (is_held_durable, cxstore/pack_put_scan_test.v); the wire's probe kept it.

fn soh_root(tag string) string {
	p := os.join_path(os.temp_dir(), 'cx-objhave-${tag}-${os.getpid()}')
	os.rmdir_all(p) or {}
	os.mkdir_all(p) or { panic('mkdir ${p}: ${err}') }
	return p
}

fn test_objects_have_of_new_addresses_lists_no_directory() {
	caps_set_all()
	root := soh_root('new')
	defer {
		os.rmdir_all(root) or {}
	}
	w := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(w), 'open: ${render_canonical(w)}'
	mut keys := []string{}
	for i in 0 .. 20 {
		r := store_stdlib_builtin_inner('store-put-doc-text', [w, store_str('[doc n=${i} [body "payload ${i}"]]')]) or {
			panic('put: ${err.msg()}')
		}
		assert !is_err_value(r), 'put: ${render_canonical(r)}'
		keys << sw_scalar(r)
	}
	store_stdlib_builtin_inner('store-close', [w]) or { panic('close') }

	// reopen lazily: the objects live in the packs, not in this session's sink
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'reopen: ${render_canonical(h)}'
	ms := store_for_guard(h) or { panic('guard') }
	assert ms.obj_pack != unsafe { nil }, 'a file:// store is pack-backed'

	before := ms.obj_pack.dir_scan_count()
	for i in 0 .. 2000 {
		digest := cxstore.object_name('fresh object ${i}'.bytes())
		assert sx_object_missing(ms, digest), 'an object never written answers MISSING'
	}
	scans := ms.obj_pack.dir_scan_count() - before
	assert scans == 0, 'objects-have listed the store directory ${scans} times for 2000 new addresses'

	// a durable object still answers HAVE (from the held-open packs): every
	// put's doc ROOT object (store_root: the doc key names the root, the wire
	// probes objects), and each answer is the composite getter's answer
	for k in keys {
		droot := store_root(ms, k) or { panic('no root for ${k}') }
		assert !sx_object_missing(ms, droot), 'a durable doc root ${droot.hex()} (doc ${k}) answers HAVE'
		assert store_graph_getter(ms).get(droot) != none, 'the getter reads doc root ${droot.hex()}'
	}
	for i in 0 .. 50 {
		digest := cxstore.object_name('fresh object ${i}'.bytes())
		assert sx_object_missing(ms, digest) == (store_graph_getter(ms).get(digest) == none), 'objects-have agrees with the getter on a new address'
	}
	store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
}
