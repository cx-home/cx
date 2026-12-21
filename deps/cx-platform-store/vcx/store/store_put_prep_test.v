module store

import code { caps_set_all, render_canonical }
import cx
import os

// cx-platform-store#17: put-doc renders, hashes and parses its document
// BEFORE the store's op-lock (PutPrep), so writers sharing a store do that
// work in parallel. The prepared put must store exactly what the unprepared
// path stores: the same key, the same document read back, the same dedup.
fn test_a_prepared_put_stores_what_the_unprepared_put_stores() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_prep_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	for url in ['mem://', 'file://${root}'] {
		h := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
		src := '[order id="7" {k: 1, a: [1 2 3]} [line sku="x" qty=2] [line sku="y" qty=1]]'
		d := cx.parse(src) or { panic(err) }
		// prepared (the guarded entry) and unprepared (the inner entry) on one doc
		k1 := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { panic('put') }
		k2 := store_stdlib_builtin_inner('store-put-doc', [h, d.elements[0]]) or { panic('put') }
		assert k1.str() == k2.str(), '${url}: prepared key ${k1} != unprepared ${k2}'
		got := store_stdlib_builtin('store-get-doc', [h, k1]) or { panic('get') }
		assert render_canonical(got) == render_canonical(d.elements[0]), '${url}: read back differs'
		l := store_stdlib_builtin('store-list-docs', [h]) or { panic('list') }
		assert l.element().items.len == 1, '${url}: the same doc twice is one doc'
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

// writers sharing one root put concurrently; every doc lands once and reads
// back (the prepared work runs outside the lock, the mutation inside it).
fn test_writers_sharing_a_root_put_in_parallel_and_every_doc_lands() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_prep_par_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	writers := 8
	per := 50
	mut hs := []cx.Node{}
	for _ in 0 .. writers {
		hs << store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	}
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn prep_writer(hs[w], w, per)
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * per
	// cx-platform-store#17 group commit: every put was covered by a flush, and
	// no more flushes ran than puts (writers that staged while a flush ran
	// share the next one)
	id := store_handle_of(hs[0]) or { panic('handle') }
	ms := store_lookup(id) or { panic('store') }
	fl := store_group_commit_flushes(ms)
	assert fl > 0 && fl <= u64(writers * per), 'group commit flushes: ${fl}'
	assert ms.gc_state.durable == ms.gc_staged
	l := store_stdlib_builtin('store-list-docs', [hs[0]]) or { panic('list') }
	assert l.element().items.len == writers * per
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
	h2 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('reopen') }
	l2 := store_stdlib_builtin('store-list-docs', [h2]) or { panic('list') }
	assert l2.element().items.len == writers * per
	store_stdlib_builtin('store-close', [h2]) or {}
}

fn prep_writer(h cx.Node, w int, per int) int {
	mut ok := 0
	for i in 0 .. per {
		d := cx.parse('[like w="${w}" i="${i}"]') or { return ok }
		r := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { continue }
		if !(r.is_element() && r.element().name == 'err') {
			ok++
		}
	}
	return ok
}
