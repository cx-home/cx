module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import cxstore

// store_put_docs_graph_57_test.v — cx-platform-store#57 (bulk load vs PostgreSQL JSONB): staging
// a document on an object-graph store builds its graph on the thread that holds the op-lock
// (cxstore.store_document: 1,264 of the serving thread's 13,441 samples through the
// 1,000,000-document load, box-p-swg3w, store 691c668). A put-docs batch of
// store_put_docs_prep_par_min documents or more builds each prepared document's graph on the prep
// workers and staging hands the store's sink the objects it does not hold. The store is the one
// staging built by itself: the same objects under the same keys in the same order, the same
// roots, the same documents read back.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

// documents that share subtrees ([status open] is one object for all of them), with a wide one
// (more children than an inline node carries), a sole string, a nested one and typed leaves
fn pdg_doc(i int) string {
	return match i % 11 {
		2 { '[doc id=g${i} [status closed] [n ${i}] [ok true] [ratio 0.${i % 10}5] [when 2026-11-14T12:${i % 60}:00Z]]' }
		4 { '[doc \'one string ${i}\']' }
		6 { '[doc id=g${i} [deep [deeper [deepest \'quartz ${i}\']]] [status open]]' }
		8 {
			mut kids := []string{}
			for k in 0 .. 40 {
				kids << '[k${k} \'v${i}-${k}\']'
			}
			'[doc id=g${i} ${kids.join(' ')}]'
		}
		else { '[doc id=g${i} lat=${i % 80}.500 lon=-${i % 170}.250 [status open] [title \'amber basin cedar ${i % 50}\'] [body \'ember fjord grove heath inlet ${i}\']]' }
	}
}

fn pdg_open(name string) cx.Node {
	caps_set_all()
	h := store_open_impl('mem://${name}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	return h
}

fn pdg_args(h cx.Node, lo int, hi int) []cx.Node {
	mut docs := []cx.Node{cap: hi - lo}
	mut names := []cx.Node{cap: hi - lo}
	for i in lo .. hi {
		d := cx.parse(pdg_doc(i)) or { panic('parse ${pdg_doc(i)}: ${err}') }
		docs << d.elements[0]
		names << store_str('orders/${i}')
	}
	return [h, store_seq(docs), cx.mk_map([cx.mk_entry('aliases', store_seq(names))])]
}

// the put-docs verb: its documents prepared, and their graphs built, on the workers
fn pdg_put_verb(h cx.Node, lo int, hi int) string {
	r := store_stdlib_builtin('store-put-docs', pdg_args(h, lo, hi)) or { panic('put-docs: ${err}') }
	assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
	return render_canonical(r)
}

// the run with nothing prepared: every graph built at staging
fn pdg_put_plain(h cx.Node, lo int, hi int) string {
	mut ms := store_for_guard(h) or { panic('no store') }
	store_lock_enter(mut ms)
	r := store_put_docs_run(pdg_args(h, lo, hi), []PutPrep{})
	store_lock_exit(mut ms)
	assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
	return render_canonical(r)
}

fn pdg_same_store(a &MemStore, b &MemStore, what string) {
	assert a.obj_sink.len() == b.obj_sink.len(), '${what}: ${a.obj_sink.len()} objects vs ${b.obj_sink.len()}'
	assert a.obj_sink.hex_keys(0) == b.obj_sink.hex_keys(0), '${what}: the objects order differs'
	assert a.obj_sink.len() == b.obj_sink.len()
	for hx in a.obj_sink.hex_keys(0) {
		assert (a.obj_sink.get_hex(hx) or { []u8{} }) == (b.obj_sink.get_hex(hx) or { []u8{} }), '${what}: object ${hx} differs'
	}
	assert store_root_keys(a) == store_root_keys(b), '${what}: the documents order differs'
}

fn test_a_sink_absorbs_anothers_objects_in_order() {
	mut s := cxstore.ObjectSink{}
	hx := s.put('x'.bytes())
	hy := s.put('y'.bytes())
	mut o := cxstore.ObjectSink{}
	o.put('y'.bytes())
	hw := o.put('w'.bytes())
	o.put('x'.bytes())
	hv := o.put('v'.bytes())
	s.absorb(o)
	assert s.hex_keys(0) == [hx.hex(), hy.hex(), hw.hex(), hv.hex()]
	assert s.len() == 4
	assert (s.get(hw) or { []u8{} }).bytestr() == 'w'
	// as the same puts made on it
	mut t := cxstore.ObjectSink{}
	for p in ['x', 'y', 'y', 'w', 'x', 'v'] {
		t.put(p.bytes())
	}
	assert t.hex_keys(0) == s.hex_keys(0)
}

fn test_a_large_batchs_graphs_are_built_on_the_workers_and_the_store_is_the_same() {
	n := store_put_docs_prep_par_min * 2 + 137
	ha := pdg_open('pdg-workers')
	hb := pdg_open('pdg-plain')
	g0 := store_put_docs_graph_runs
	ra := pdg_put_verb(ha, 0, n)
	assert store_put_docs_graph_runs - g0 == 1, 'a ${n}-document put-docs built its graphs on the workers ${store_put_docs_graph_runs - g0} times'
	rb := pdg_put_plain(hb, 0, n)
	assert store_put_docs_graph_runs - g0 == 1
	assert ra == rb, 'the addresses differ'
	mut a := store_for_guard(ha) or { panic('no store') }
	mut b := store_for_guard(hb) or { panic('no store') }
	pdg_same_store(a, b, 'one batch')
	// a second large batch that overlaps the first: the held documents' graphs are not staged again
	ra2 := pdg_put_verb(ha, n - 600, n + 900)
	rb2 := pdg_put_plain(hb, n - 600, n + 900)
	assert ra2 == rb2
	pdg_same_store(a, b, 'an overlapping batch')
	assert store_root_count(a) == n + 900
	// the documents read back the same
	for i in [0, 2, 4, 6, 8, n - 1, n + 899] {
		ga := store_stdlib_builtin_inner('store-get-alias-doc', [ha, store_str('orders/${i}')]) or { panic('get') }
		gb := store_stdlib_builtin_inner('store-get-alias-doc', [hb, store_str('orders/${i}')]) or { panic('get') }
		assert !is_err_value(ga), 'orders/${i}: ${render_canonical(ga)}'
		assert render_canonical(ga) == render_canonical(gb), 'orders/${i} reads back differently'
	}
}

fn test_a_small_batch_builds_its_graphs_at_staging() {
	h := pdg_open('pdg-small')
	g0 := store_put_docs_graph_runs
	pdg_put_verb(h, 0, 60)
	assert store_put_docs_graph_runs == g0, 'a 60-document put-docs went to the workers for its graphs'
	mut ms := store_for_guard(h) or { panic('no store') }
	assert store_root_count(ms) == 60
}

fn test_graphs_by_item_follow_the_prepared_documents() {
	h := pdg_open('pdg-items')
	ms := store_for_guard(h) or { panic('no store') }
	args := pdg_args(h, 0, store_put_docs_prep_par_min + 3)
	preps := store_put_docs_preps(ms, args)
	assert preps.len == store_put_docs_prep_par_min + 3
	graphs := store_put_docs_graphs(ms, preps)
	assert graphs.len == preps.len
	for i, g in graphs {
		assert g.built == (preps[i].ok && preps[i].parsed), 'item ${i}'
		if g.built {
			mut s := cxstore.ObjectSink{}
			root := cxstore.store_document(mut s, preps[i].doc(), cxstore.default_fanout)
			assert g.root == root, 'item ${i}: the root differs'
			assert g.sink.hex_keys(0) == s.hex_keys(0), 'item ${i}: the objects differ'
		}
	}
	// under the threshold: none
	assert store_put_docs_graphs(ms, preps[..100]).len == 0
}
