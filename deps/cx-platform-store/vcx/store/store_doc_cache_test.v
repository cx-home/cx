module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_doc_cache_test.v — store.md §6.5d (cx-platform-store#93): the decoded-document
// cache. A store opened with `doc-cache=N` keeps up to N decoded documents by content
// hash, so a scan (a path query, a `$store:source`, a comprehension's generator, a SQL
// FROM) decodes each document once, not once a statement. Cached ≡ uncached: every query
// answers what the same documents answer on a store without it (rows, documents, order),
// across puts and deletes; the cache never holds more than N documents; a store without
// the option keeps none.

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

fn dc_open(url string, n string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if n != '' {
		if e := store_doc_cache_apply(h, n) {
			panic('doc-cache: ${render_canonical(e)}')
		}
	}
	return h
}

fn dc_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn dc_delete(h cx.Node, hash string) {
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hash)]) or {
		panic('delete: ${err}')
	}
	assert !is_err_value(r), 'delete: ${render_canonical(r)}'
}

// the rows (document, payload) or the error value, as text
fn dc_query(h cx.Node, path string) string {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	mut rows := []string{}
	if !is_err_value(r) && r.is_element() {
		for it in r.element().items {
			if it.is_element() && it.element().name == 'result' {
				rows << '${sw_attr(it.element(), 'doc')} ${render_canonical(it.element().items[0])}'
			}
		}
	} else {
		rows << render_canonical(r)
	}
	return rows.join(' | ')
}

fn dc_source(h cx.Node, path string) string {
	r := store_source([h, store_str(path)]) or { panic('source: none') }
	return render_canonical(r)
}

// (hits, misses, entries) of the store's cache; (-1, -1, -1) when it keeps none
fn dc_counts(h cx.Node) (int, int, int) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.doc_cache == unsafe { nil } {
		return -1, -1, -1
	}
	return ms.doc_cache.hits, ms.doc_cache.misses, ms.doc_cache.nodes.len
}

const dc_docs = [
	"[orders id=1 customer_id=2 sku='SKU-1' qty=1 total=100 paid=true]",
	"[orders id=2 customer_id=1 sku='SKU-2' qty=2 total=240 paid=false]",
	"[customers id=1 name='c1' city='city1' vip=false]",
	"[customers id=2 name='c2' city='city2' vip=true]",
	"[products sku='SKU-1' name='p1' price=100]",
	"[orders id=3 customer_id=2 sku='SKU-2' qty=3 total=360 paid=true [note 'gift']]",
]

const dc_paths = ['//orders', '//customers', '//orders[= $_@paid true]', '//note', '//*', '//orders/@total']

fn test_doc_cache_answers_the_uncached_rows_and_decodes_once() {
	base := os.join_path(os.temp_dir(), 'cx_dc_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	for pair in [['mem://dc-plain', 'mem://dc-a'], ['file://${base}/plain', 'file://${base}/dc']] {
		url := pair[1]
		plain := dc_open(pair[0], '')
		dc := dc_open(url, '64')
		for d in dc_docs {
			assert dc_put(plain, d) == dc_put(dc, d)
		}
		for p in dc_paths {
			want := dc_query(plain, p)
			assert want != '', '${url} ${p}: the plain store answers nothing'
			assert dc_query(dc, p) == want, '${url} ${p}: first read'
			assert dc_query(dc, p) == want, '${url} ${p}: second read (from the cache)'
			assert dc_source(dc, p) == dc_source(plain, p), '${url} ${p}: source form'
		}
		hits, misses, entries := dc_counts(dc)
		// each of the six documents decoded once, every later visit a hit
		assert misses == dc_docs.len, '${url}: misses ${misses}, want ${dc_docs.len} (one decode a document)'
		assert entries == dc_docs.len
		assert hits == dc_paths.len * 3 * dc_docs.len - misses, '${url}: hits ${hits}'
		ph, pm, pe := dc_counts(plain)
		assert ph == -1 && pm == -1 && pe == -1, '${url}: a store without doc-cache keeps no cache'
	}
}

fn test_doc_cache_follows_puts_and_deletes() {
	plain := dc_open('mem://dc-pd-plain', '')
	dc := dc_open('mem://dc-pd', '64')
	mut hs := []string{}
	for d in dc_docs[..3] {
		dc_put(plain, d)
		hs << dc_put(dc, d)
	}
	assert dc_query(dc, '//orders') == dc_query(plain, '//orders')
	// a put after a cached read: the new document answers
	dc_put(plain, dc_docs[5])
	dc_put(dc, dc_docs[5])
	assert dc_query(dc, '//orders') == dc_query(plain, '//orders')
	assert dc_query(dc, '//orders').contains('[orders id=3 ')
	// a delete after a cached read: the deleted document answers no more
	dc_delete(plain, hs[0])
	dc_delete(dc, hs[0])
	got := dc_query(dc, '//orders')
	assert got == dc_query(plain, '//orders')
	assert !got.contains('[orders id=1 '), got
}

fn test_doc_cache_holds_at_most_n_documents() {
	plain := dc_open('mem://dc-cap-plain', '')
	dc := dc_open('mem://dc-cap', '2')
	for d in dc_docs {
		dc_put(plain, d)
		dc_put(dc, d)
	}
	for _ in 0 .. 3 {
		assert dc_query(dc, '//*') == dc_query(plain, '//*')
	}
	_, _, entries := dc_counts(dc)
	assert entries <= 2, 'doc-cache=2 holds ${entries} documents'
}

fn test_doc_cache_option_values() {
	off := dc_open('mem://dc-off', '0')
	h, m, e := dc_counts(off)
	assert h == -1 && m == -1 && e == -1, 'doc-cache=0 keeps no cache'
	caps_set_all()
	bad := store_open_impl('mem://dc-bad', '', '', false, true, map[string]string{})
	for v in ['many', '-1', '1.5'] {
		e2 := store_doc_cache_apply(bad, v) or { panic('doc-cache=${v} was taken') }
		assert render_canonical(e2).contains('CXER0108'), 'doc-cache=${v}: ${render_canonical(e2)}'
	}
}

// store.md §6.5d: with doc-cache, a planar query's `[$store:source S "PATH"]` generator (so a
// SQL FROM / JOIN table) reads the source a statement before it answered when the store holds
// the same documents in the same order (cx-platform-store#93: every statement re-read every
// source), as a new value each time (the evaluator keys a join's hash by the source value). A
// put or a delete between them reads anew; the rows are the uncached store's.
fn dc_sql(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or { panic('sql: ${err}') }
	return render_canonical(r)
}

fn dc_src_counts(h cx.Node) (int, int) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.doc_cache == unsafe { nil } {
		return -1, -1
	}
	return ms.doc_cache.src_hits, ms.doc_cache.src_misses
}

fn test_doc_cache_reads_a_planar_source_once_per_store_state() {
	plain := dc_open('mem://dc-src-plain', '')
	dc := dc_open('mem://dc-src', '64')
	mut hs := []string{}
	for d in dc_docs {
		dc_put(plain, d)
		hs << dc_put(dc, d)
	}
	q := 'SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.customer_id ORDER BY o.id'
	want := dc_sql(plain, q)
	assert want.contains('c2') && !want.contains('err'), 'plain: ${want}'
	assert dc_sql(dc, q) == want
	h1, m1 := dc_src_counts(dc)
	assert m1 == 2 && h1 == 0, 'first statement: hits ${h1} misses ${m1}'
	assert dc_sql(dc, q) == want
	assert dc_sql(dc, q) == want
	h2, m2 := dc_src_counts(dc)
	assert m2 == 2 && h2 == 4, 'two more statements: hits ${h2} misses ${m2}'
	// another join condition over the same sources answers its own rows
	q2 := 'SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.id ORDER BY o.id'
	assert dc_sql(dc, q2) == dc_sql(plain, q2)
	assert dc_sql(dc, q2) != want
	// a delete, then a put: read anew, the uncached store's rows
	dc_delete(plain, hs[0])
	dc_delete(dc, hs[0])
	assert dc_sql(dc, q) == dc_sql(plain, q)
	assert dc_sql(dc, q) != want
	dc_put(plain, dc_docs[0])
	dc_put(dc, dc_docs[0])
	assert dc_sql(dc, q) == dc_sql(plain, q)
}

// the same over a store with a cold tier (a checkpointed file store): a delete of a document
// the checkpoint holds, a put of it again, and a second checkpoint each read anew
fn test_doc_cache_source_follows_a_cold_tier() {
	base := os.join_path(os.temp_dir(), 'cx_dc_cold_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := dc_open('file://${base}/plain', '')
	dc := dc_open('file://${base}/dc', '64')
	mut ms := store_for_guard(dc) or { panic('no store') }
	ms.refs_floor = 2
	mut hs := []string{}
	for i in 1 .. 41 {
		d := "[orders id=${i} customer_id=${i % 5 + 1} sku='SKU-1' qty=1 total=${i * 10} paid=true]"
		dc_put(plain, d)
		hs << dc_put(dc, d)
	}
	for i in 1 .. 6 {
		d := "[customers id=${i} name='c${i}' city='x' vip=false]"
		dc_put(plain, d)
		dc_put(dc, d)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }, 'the flush made a cold tier'
	q := 'SELECT o.id, c.name FROM orders o JOIN customers c ON c.id = o.customer_id ORDER BY o.id'
	want := dc_sql(plain, q)
	assert dc_sql(dc, q) == want
	assert dc_sql(dc, q) == want
	h1, _ := dc_src_counts(dc)
	assert h1 == 2, 'the second statement read both sources from the cache: hits ${h1}'
	// a delete of a document the cold tier holds
	dc_delete(plain, hs[3])
	dc_delete(dc, hs[3])
	got := dc_sql(dc, q)
	assert got == dc_sql(plain, q)
	assert got != want
	// the same document put again
	dc_put(plain, "[orders id=4 customer_id=5 sku='SKU-1' qty=1 total=40 paid=true]")
	dc_put(dc, "[orders id=4 customer_id=5 sku='SKU-1' qty=1 total=40 paid=true]")
	assert dc_sql(dc, q) == dc_sql(plain, q)
	// more documents and a second checkpoint
	for i in 41 .. 61 {
		d := "[orders id=${i} customer_id=${i % 5 + 1} sku='SKU-1' qty=1 total=${i * 10} paid=true]"
		dc_put(plain, d)
		dc_put(dc, d)
	}
	assert dc_sql(dc, q) == dc_sql(plain, q)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert dc_sql(dc, q) == dc_sql(plain, q)
	dc_delete(plain, hs[10])
	dc_delete(dc, hs[10])
	assert dc_sql(dc, q) == dc_sql(plain, q)
}

// store.md §6.6 "Nothing is built by default" (cx-platform-store#94): a store opened with no
// option keeps no cache after a scan, a join and a group-by through the SQL facade, and its
// status names none; a store opened with doc-cache=N names the option and what it holds.
fn test_sql_facade_keeps_no_cache_by_default_and_status_names_one() {
	plain := dc_open('mem://dc-sql94-plain', '')
	dc := dc_open('mem://dc-sql94', '16')
	for d in dc_docs {
		assert dc_put(plain, d) == dc_put(dc, d)
	}
	for sq in ['SELECT id, total FROM orders WHERE total > 150 ORDER BY id',
		'SELECT o.id, c.name FROM orders o JOIN customers c ON o.customer_id = c.id ORDER BY o.id',
		'SELECT paid, count(*) AS n, sum(total) AS t FROM orders GROUP BY paid ORDER BY paid'] {
		assert dc_sql(plain, sq) == dc_sql(dc, sq), sq
	}
	h, m, e := dc_counts(plain)
	assert h == -1 && m == -1 && e == -1, 'a store opened with no option keeps no cache after SQL'
	ps := render_canonical(store_stdlib_builtin_inner('store-status', [plain]) or { panic('status') })
	assert !ps.contains('doc-cache=') && !ps.contains('cached='), ps
	_, _, n := dc_counts(dc)
	cs := render_canonical(store_stdlib_builtin_inner('store-status', [dc]) or { panic('status') })
	assert n > 0
	assert cs.contains('doc-cache=16 cached=${n} cached-sources='), cs
}
