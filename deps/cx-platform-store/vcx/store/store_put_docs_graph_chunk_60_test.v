module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_put_docs_graph_chunk_60_test.v — cx-platform-store#60 (the four-writer row's server
// memory, 293.8 MB against 287.6 on kit Q) and #57: a put-docs batch built the object graph of
// EVERY prepared document on the workers before it staged the first one, so a 10,000-document
// batch held 10,000 graphs, each in a sink of its own, beside its prepared documents. The load's
// peak heap rose with it (marked 210 MB at a collection where the build without the lever read
// 121), the daemon mapped 15 to 17 arenas where it had mapped 12, and the write rows that follow
// the load on the same daemon read 277 to 294 MB where they had read 224 to 242 (box-p-swj1).
// The batch builds its graphs store_put_docs_graph_chunk documents at a time, on the same
// workers, as staging reaches them: it never holds more than a chunk of them, and the store is
// the one staging builds by itself.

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

fn pgc_doc(i int) string {
	return match i % 7 {
		2 { '[doc id=g${i} [status closed] [n ${i}] [ok true]]' }
		4 { '[doc \'one string ${i}\']' }
		6 { '[doc id=g${i} [deep [deeper [deepest \'quartz ${i}\']]] [status open]]' }
		else { '[doc id=g${i} lat=${i % 80}.500 lon=-${i % 170}.250 [status open] [title \'amber basin cedar ${i % 50}\'] [body \'ember fjord grove heath inlet ${i}\']]' }
	}
}

fn pgc_open(name string) cx.Node {
	caps_set_all()
	h := store_open_impl('mem://${name}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	return h
}

fn pgc_args(h cx.Node, lo int, hi int) []cx.Node {
	mut docs := []cx.Node{cap: hi - lo}
	mut names := []cx.Node{cap: hi - lo}
	for i in lo .. hi {
		d := cx.parse(pgc_doc(i)) or { panic('parse ${pgc_doc(i)}: ${err}') }
		docs << d.elements[0]
		names << store_str('orders/${i}')
	}
	return [h, store_seq(docs), cx.mk_map([cx.mk_entry('aliases', store_seq(names))])]
}

fn pgc_put_verb(h cx.Node, lo int, hi int) string {
	r := store_stdlib_builtin('store-put-docs', pgc_args(h, lo, hi)) or { panic('put-docs: ${err}') }
	assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
	return render_canonical(r)
}

// the run with nothing prepared: every graph built at staging
fn pgc_put_plain(h cx.Node, lo int, hi int) string {
	mut ms := store_for_guard(h) or { panic('no store') }
	store_lock_enter(mut ms)
	r := store_put_docs_run(pgc_args(h, lo, hi), []PutPrep{})
	store_lock_exit(mut ms)
	assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
	return render_canonical(r)
}

fn pgc_same_store(a &MemStore, b &MemStore, what string) {
	assert a.obj_sink.len() == b.obj_sink.len(), '${what}: ${a.obj_sink.len()} objects vs ${b.obj_sink.len()}'
	assert a.obj_sink.hex_keys(0) == b.obj_sink.hex_keys(0), '${what}: the objects order differs'
	for hx in a.obj_sink.hex_keys(0) {
		assert (a.obj_sink.get_hex(hx) or { []u8{} }) == (b.obj_sink.get_hex(hx) or { []u8{} }), '${what}: object ${hx} differs'
	}
	assert store_root_keys(a) == store_root_keys(b), '${what}: the documents order differs'
}

fn test_a_large_batch_builds_its_graphs_a_chunk_at_a_time() {
	n := store_put_docs_graph_chunk * 2 + 300
	ha := pgc_open('pgc-chunks')
	hb := pgc_open('pgc-plain')
	g0 := store_put_docs_graph_runs
	c0 := store_put_docs_graph_chunks
	store_put_docs_graph_live_max = 0
	ra := pgc_put_verb(ha, 0, n)
	assert store_put_docs_graph_runs - g0 == 1, 'a ${n}-document put-docs went to the workers for its graphs ${store_put_docs_graph_runs - g0} times'
	assert store_put_docs_graph_chunks - c0 == 3, 'a ${n}-document put-docs built its graphs in ${store_put_docs_graph_chunks - c0} chunks of ${store_put_docs_graph_chunk}'
	assert store_put_docs_graph_live_max > 0 && store_put_docs_graph_live_max <= store_put_docs_graph_chunk, 'the batch held ${store_put_docs_graph_live_max} graphs at once'
	rb := pgc_put_plain(hb, 0, n)
	assert ra == rb, 'the addresses differ'
	mut a := store_for_guard(ha) or { panic('no store') }
	mut b := store_for_guard(hb) or { panic('no store') }
	pgc_same_store(a, b, 'one batch')
	// a second batch that overlaps the first and ends inside a chunk
	ra2 := pgc_put_verb(ha, n - 700, n + 1900)
	rb2 := pgc_put_plain(hb, n - 700, n + 1900)
	assert ra2 == rb2
	pgc_same_store(a, b, 'an overlapping batch')
	assert store_root_count(a) == n + 1900
	for i in [0, 2, 4, 6, store_put_docs_graph_chunk - 1, store_put_docs_graph_chunk, n - 1, n + 1899] {
		ga := store_stdlib_builtin_inner('store-get-alias-doc', [ha, store_str('orders/${i}')]) or { panic('get') }
		gb := store_stdlib_builtin_inner('store-get-alias-doc', [hb, store_str('orders/${i}')]) or { panic('get') }
		assert !is_err_value(ga), 'orders/${i}: ${render_canonical(ga)}'
		assert render_canonical(ga) == render_canonical(gb), 'orders/${i} reads back differently'
	}
}

fn test_a_batch_within_one_chunk_is_one_chunk_and_a_small_one_none() {
	h := pgc_open('pgc-one')
	g0 := store_put_docs_graph_runs
	c0 := store_put_docs_graph_chunks
	pgc_put_verb(h, 0, store_put_docs_prep_par_min + 10)
	assert store_put_docs_graph_runs - g0 == 1 && store_put_docs_graph_chunks - c0 == 1
	pgc_put_verb(h, 5000, 5060)
	assert store_put_docs_graph_runs - g0 == 1 && store_put_docs_graph_chunks - c0 == 1, 'a 60-document put-docs went to the workers for its graphs'
}
