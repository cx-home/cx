module store

// cx-platform-store#171: the bar row of cx-platform-store#93 read the serving
// process 35.5 MB larger after the #2037 landing (store 7d145b7, 12-05): the
// warm-up count(*)'s column-cache visit read every cold document by a search
// of the cold doc index by its key, and each search's blocks went into the
// process-wide cold block cache — one visit of 1.11 M documents left the
// cache at its 32 MiB bound (8,192 4 KiB blocks, malloc_history of the
// serving process). The visit walks each level's records: it reads the root
// at the record and its misses do not fill the cache, which holds what point
// lookups read again. Red before the fix: the cache holds ~its bound after
// the visit.
import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

const cv171_docs = 40_000
const cv171_batch = 2_000

fn cv171_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{cap: n}
	mut names := []string{cap: n}
	for i in from .. from + n {
		d := cx.parse('[orders id=${i} total=${(i * 13) % 900} paid=true]') or { panic(err) }
		docs << d.elements[0]
		names << 'o/${i}'
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names.map(store_str(it))))])]) or {
		panic('put-docs')
	}
	assert !is_err_value(r), render_canonical(r)
}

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

fn cv171_count(h cx.Node) []string {
	mut s := PgSession{
		local: h
	}
	rows, _, _, perr := pg_run(mut s, 'SELECT count(*) AS n FROM orders', []?string{},
		[]int{})
	if m := perr {
		panic('count: ${m.bytestr()}')
	}
	return rows.map(render_canonical(it))
}

fn test_a_col_cache_visit_leaves_the_cold_block_cache_as_it_found_it_171() {
	$if windows {
		return
	}
	caps_set_all()
	// 1 MiB (256 blocks): far less than the doc index of 40,000 documents
	if e := cold_cache_apply('1') {
		panic(render_canonical(e))
	}
	root := os.join_path(os.temp_dir(), 'cx_store_cv171_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		cold_cache_apply('32') or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	assert !is_err_value(h), render_canonical(h)
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	ms.refs_floor = 4
	for b in 0 .. cv171_docs / cv171_batch {
		cv171_put(h, b * cv171_batch, cv171_batch)
	}
	// a flush checkpoints what the refs floor lets it: flush until every root is cold
	for _ in 0 .. 8 {
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		if ms.obj_roots.len == 0 {
			break
		}
	}
	assert ms.cold != unsafe { nil }, 'the refs checkpoint made a cold tier'
	// most roots are cold (a checkpoint in flight may keep the newest batches hot: 8,000 and
	// 10,000 of 40,000 on box-p): their visit reads a cold index of over 2 MB, the cache holds 1 MiB
	assert ms.obj_roots.len <= cv171_docs / 2, 'most roots are cold: ${ms.obj_roots.len} of ${cv171_docs} hot'
	if e := store_col_cache_apply(h, '400000000') {
		panic('col-cache: ${render_canonical(e)}')
	}
	b0 := cold_cache_bytes()
	rows := cv171_count(h)
	b1 := cold_cache_bytes()
	println('cv171: count ${rows}; cold cache bytes before the visit ${b0}, after ${b1}')
	assert rows.len == 1 && rows[0].contains('${cv171_docs}'), 'count: ${rows}'
	assert b1 - b0 <= 64 * 1024, 'the visit kept ${b1 - b0} bytes of blocks in the cold block cache'
	// the same answer as a visit that reads each document by its key
	l := ms.cold.levels[0]
	key := l.doc_key_at(l.doc_order_rec(0))
	by_key := store_doc_node(ms, key) or { panic('by key: ${err.msg()}') }
	at_rec := store_cold_doc_node(ms, key, l.doc_root_at(l.doc_order_rec(0))) or {
		panic('at its record: ${err.msg()}')
	}
	assert render_canonical(by_key) == render_canonical(at_rec)
}
