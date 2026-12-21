module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_col_cache_test.v — store.md §6.6a (cx-platform-store#93 slice 3; RULING
// COLCACHE-93 (a), operator 18:33 ET 12-01): `col-cache=BYTES`, the one stated
// option of the SQL path. A store opened with it keeps, for each path a planar
// query scanned as columns, the columns read so far (the union of the names) —
// memory only, at most BYTES of column buffers, nothing written — and answers
// a later statement's scan from them while the store holds the same documents
// in the same order (the doc-cache's rule: the same cold stack, the same
// deleted cold keys, the same hot keys). Off by default: a store opened without
// it keeps nothing and its status names none (cx-platform-store#94).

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

fn cc_open(url string, bytes string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if bytes != '' {
		if e := store_col_cache_apply(h, bytes) {
			panic('col-cache: ${render_canonical(e)}')
		}
	}
	return h
}

fn cc_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn cc_delete(h cx.Node, hash string) {
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hash)]) or {
		panic('delete: ${err}')
	}
	assert !is_err_value(r), 'delete: ${render_canonical(r)}'
}

fn cc_sql(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		panic('sql: ${err}')
	}
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

fn cc_counts(h cx.Node) (int, int, i64) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.col_cache == unsafe { nil } {
		return -1, -1, -1
	}
	cc := unsafe { ms.col_cache }
	return cc.hits, cc.misses, cc.held_bytes()
}

fn cc_status(h cx.Node) string {
	return render_canonical(store_stdlib_builtin_inner('store-status', [h]) or { panic('status') })
}

fn cc_fill(plain cx.Node, cc cx.Node, n int) []string {
	mut hs := []string{}
	for i in 1 .. 21 {
		d := '[customers id=${i} name="c${i}" city="t${i % 4}"]'
		cc_put(plain, d)
		cc_put(cc, d)
	}
	for i in 1 .. n + 1 {
		d := '[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		cc_put(plain, d)
		hs << cc_put(cc, d)
	}
	return hs
}

const cc_q4 = 'SELECT c.city, count(*) AS n, sum(o.total) AS revenue FROM orders o JOIN customers c ON c.id = o.customer_id GROUP BY c.city'
const cc_q1 = 'SELECT o.id, c.name, o.total FROM orders o JOIN customers c ON c.id = o.customer_id ORDER BY o.total DESC, o.id LIMIT 3'

fn cc_visits(h cx.Node) (int, int) {
	ms := store_for_guard(h) or { panic('no store') }
	cc := unsafe { ms.col_cache }
	return cc.visits, cc.decoded
}

// the first column scan makes one visit of the documents that fills the cache for both
// sources (every scalar attribute of each); the second source and every later statement,
// whatever names it reads, are hits that answer the uncached rows
fn test_col_cache_answers_the_uncached_rows_and_scans_once() {
	plain := cc_open('mem://cc-a-plain', '')
	cc := cc_open('mem://cc-a', '100000000')
	cc_fill(plain, cc, 200)
	want := cc_sql(plain, cc_q4)
	assert cc_sql(cc, cc_q4) == want
	h0, m0, b0 := cc_counts(cc)
	assert h0 == 1 && m0 == 1 && b0 > 0, 'first statement: hits ${h0} misses ${m0} bytes ${b0}'
	v0, d0 := cc_visits(cc)
	assert v0 == 1 && d0 == 220, 'first statement: visits ${v0} documents decoded ${d0}'
	assert cc_sql(cc, cc_q4) == want
	h1, m1, _ := cc_counts(cc)
	assert h1 == 3 && m1 == 1, 'second statement: hits ${h1} misses ${m1}'
	// q1 reads o.id and c.name: kept by the visit, no rescan
	assert cc_sql(cc, cc_q1) == cc_sql(plain, cc_q1)
	h2, m2, _ := cc_counts(cc)
	assert h2 == 5 && m2 == 1, 'q1: hits ${h2} misses ${m2}'
	// a source no attribute of which is read
	assert cc_sql(cc, 'SELECT count(*) FROM orders') == cc_sql(plain, 'SELECT count(*) FROM orders')
	h3, m3, _ := cc_counts(cc)
	assert h3 == 6 && m3 == 1, 'count(*): hits ${h3} misses ${m3}'
	v1, d1 := cc_visits(cc)
	assert v1 == 1 && d1 == 220, 'after four statements: visits ${v1} decoded ${d1}'
	// a store without the option keeps nothing
	hp, mp, bp := cc_counts(plain)
	assert hp == -1 && mp == -1 && bp == -1
}

// a count(*) first: its marker scan makes the visit, and a join after it is all hits
fn test_col_cache_count_first_fills_every_table() {
	plain := cc_open('mem://cc-cnt-plain', '')
	cc := cc_open('mem://cc-cnt', '100000000')
	cc_fill(plain, cc, 50)
	assert cc_sql(cc, 'SELECT count(*) FROM orders') == cc_sql(plain, 'SELECT count(*) FROM orders')
	assert cc_sql(cc, cc_q1) == cc_sql(plain, cc_q1)
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
	v, d := cc_visits(cc)
	h, m, _ := cc_counts(cc)
	assert v == 1 && d == 70 && m == 1 && h == 4, 'visits ${v} decoded ${d} hits ${h} misses ${m}'
}

// the cached list answers each name's cells as the uncached scan does: rows, order, kinds,
// absent cells; with no column copied (a second read shares the first's chunks)
fn test_col_cache_list_equals_the_scan() {
	cc := cc_open('mem://cc-eq', '100000000')
	cc_put(cc, '[orders id=1 total=5 note="a" paid=true]')
	cc_put(cc, '[orders id=2 total="many" paid=false]')
	cc_put(cc, '[shop [orders id=3 total=7.5 note="b"] [orders id=4 note=null]]')
	cc_put(cc, '[orders total=9 id=5]')
	names := ['id', 'total', 'note', 'paid']
	got := store_columns_cached(cc, '//orders', names, []string{}) or { panic('none') }
	raw := store_columns_names_call(cc, '//orders', names) or { panic('none') }
	assert cc_cells(got, names) == cc_cells(raw, names)
	assert cc_cells(got, names).len == 5
	again := store_columns_cached(cc, '//orders', ['id'], []string{}) or { panic('none') }
	gl := got.shaped_record_list() or { panic('not a list') }
	al := again.shaped_record_list() or { panic('not a list') }
	assert voidptr(gl.chunks[0]) == voidptr(al.chunks[0]), 'a hit shares the chunks'
	v, _ := cc_visits(cc)
	assert v == 1
}

// each row's cells for `names`, rendered (an absent cell reads `-`)
fn cc_cells(v cx.Node, names []string) []string {
	l := v.shaped_record_list() or { panic('not a list: ${render_canonical(v)}') }
	mut out := []string{}
	for i in 0 .. l.len() {
		r := l.record(i)
		mut cells := []string{}
		for n in names {
			mut c := '-'
			for j in 0 .. r.map_len() {
				e := r.map_entry_at(j)
				if e.key_value.string_value() == n {
					c = render_canonical(e.value)
				}
			}
			cells << c
		}
		out << cells.join('|')
	}
	return out
}

// a put continues the visit — its document joins the kept lists and the summary, no document
// is read again (cx-platform-store#109 slice P); a delete still makes the next scan visit
fn test_col_cache_a_put_and_a_delete_continue_the_visit() {
	plain := cc_open('mem://cc-w-plain', '')
	cc := cc_open('mem://cc-w', '100000000')
	hs := cc_fill(plain, cc, 30)
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
	v0, d0 := cc_visits(cc)
	assert v0 == 1 && d0 == 50, 'the first statement: visits ${v0} decoded ${d0}'
	cc_put(plain, '[orders id=31 customer_id=2 total=5 paid=true]')
	cc_put(cc, '[orders id=31 customer_id=2 total=5 paid=true]')
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
	assert cc_sql(cc, cc_q1) == cc_sql(plain, cc_q1)
	v1, d1 := cc_visits(cc)
	assert v1 == 1 && d1 == 51, 'a put: visits ${v1} decoded ${d1} (the one visit, and the put\'s document)'
	cc_delete(plain, hs[2])
	cc_delete(cc, hs[2])
	assert cc_sql(cc, cc_q1) == cc_sql(plain, cc_q1)
	v2, d2 := cc_visits(cc)
	// slice D: the delete is followed (that order gave its columns' first values: the summary
	// is refilled from the kept lists) — no visit, no document decoded by a statement
	assert v2 == 1 && d2 == 51, 'a delete: visits ${v2} decoded ${d2}'
}

const cc_q_all = 'SELECT * FROM orders ORDER BY id'

// deletes a standing visit follows (cx-platform-store#109 slice D, done-when 3): a row of a
// sealed chunk, a row put since the visit (the tail), a put deleted before any read, a row of
// the cold tier — each read at once answers as the uncached store with no visit; a delete of a
// document that gave one of a column's first 64 values (here: the first order) visits again
fn test_col_cache_a_delete_takes_its_rows_out() {
	plain := cc_open('mem://cc-del-plain', '')
	cc := cc_open('mem://cc-del', '100000000')
	hs := cc_fill(plain, cc, 200)
	qs := [cc_q4, cc_q1, cc_q_all, cc_q_cols, 'SELECT count(*) AS n, sum(total) AS t FROM orders',
		'SELECT count(*) AS n FROM customers']
	for q in qs {
		assert cc_sql(cc, q) == cc_sql(plain, q), q
	}
	v0, _ := cc_visits(cc)
	check := fn [qs, plain, cc, v0] (what string) {
		for q in qs {
			assert cc_sql(cc, q) == cc_sql(plain, q), '${what}: ${q}'
		}
		v, _ := cc_visits(cc)
		assert v == v0, '${what}: ${v - v0} more visits'
	}
	cc_delete(plain, hs[150])
	cc_delete(cc, hs[150])
	check('a sealed row')
	cc_delete(plain, hs[100])
	cc_delete(cc, hs[100])
	cc_delete(plain, hs[180])
	cc_delete(cc, hs[180])
	check('two sealed rows')
	d := '[orders id=501 customer_id=3 total=77 paid=true]'
	cc_put(plain, d)
	k := cc_put(cc, d)
	check('a put')
	cc_delete(plain, k)
	cc_delete(cc, k)
	check('the put deleted (a tail row)')
	d2 := '[orders id=502 customer_id=4 total=78 paid=false]'
	cc_put(plain, d2)
	k2 := cc_put(cc, d2)
	cc_delete(plain, k2)
	cc_delete(cc, k2)
	check('a put deleted before a read')
	cc_put(plain, d2)
	cc_put(cc, d2)
	cc_delete(plain, hs[120])
	cc_delete(cc, hs[120])
	check('a put and a delete before a read')
	ms := store_for_guard(cc) or { panic('no store') }
	src := ms.col_cache.srcs['//orders'] or { panic('orders is not kept') }
	l := src.list.shaped_record_list() or { panic('not a list') }
	assert l.len() == 197, 'orders: ${l.len()} rows kept'
	// first carriers (slice D2): the first order gave the first values of every column, the
	// next ones the next; a customer (each of the 20 is one of its columns' first 64); a column
	// one row had; a table one row had — the summary is refilled from the kept lists
	cc_delete(plain, hs[0])
	cc_delete(cc, hs[0])
	check('the first row')
	for i in [1, 2, 3, 63] {
		cc_delete(plain, hs[i])
		cc_delete(cc, hs[i])
	}
	check('four first-64 rows before a read')
	dc := '[customers id=41 name="c41" city="t9" vip=true]'
	cc_put(plain, dc)
	kc := cc_put(cc, dc)
	check('a customer with a new column')
	cc_delete(plain, kc)
	cc_delete(cc, kc)
	check('the customer (one of each column\'s first 64)')
	dn := '[orders id=601 customer_id=2 total=1 paid=true note="only"]'
	cc_put(plain, dn)
	kn := cc_put(cc, dn)
	check('a row with a new column')
	assert cc_sql(cc, cc_q_cols).contains('note')
	cc_delete(plain, kn)
	cc_delete(cc, kn)
	check('the column\'s one row')
	assert !cc_sql(cc, cc_q_cols).contains('note')
	dr := '[refunds id=1 order_id=9 amount=3]'
	cc_put(plain, dr)
	kr := cc_put(cc, dr)
	check('a row of a new table')
	assert cc_sql(cc, cc_q_cols).contains('refunds')
	cc_delete(plain, kr)
	cc_delete(cc, kr)
	check('the table\'s one row')
	assert !cc_sql(cc, cc_q_cols).contains('refunds')
}

// a delete of a cold document (a flushed store's) is followed as a hot one is
fn test_col_cache_a_cold_delete_takes_its_rows_out() {
	base := os.join_path(os.temp_dir(), 'cx_cc_cdel_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := cc_open('file://${base}/plain', '')
	cc := cc_open('file://${base}/cc', '100000000')
	mut ms := store_for_guard(cc) or { panic('no store') }
	ms.refs_floor = 2
	hs := cc_fill(plain, cc, 200)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }, 'the flush made a cold tier'
	qs := [cc_q4, cc_q_all, 'SELECT count(*) AS n, sum(total) AS t FROM orders']
	for q in qs {
		assert cc_sql(cc, q) == cc_sql(plain, q), q
	}
	v0, _ := cc_visits(cc)
	cc_delete(plain, hs[120])
	cc_delete(cc, hs[120])
	cc_delete(plain, hs[170])
	cc_delete(cc, hs[170])
	for q in qs {
		assert cc_sql(cc, q) == cc_sql(plain, q), 'cold deletes: ${q}'
	}
	v1, _ := cc_visits(cc)
	assert v1 == v0, 'cold deletes: ${v1 - v0} more visits'
}
const cc_q_cols = "SELECT table_name, column_name, ordinal_position, data_type, is_nullable FROM information_schema.columns ORDER BY table_name, ordinal_position"

// puts of every kind a visit meets — a row of a kept table, a row with an attribute no row
// had, a row without one every row had, the first row of a new table, many rows (the tail
// joins the sealed chunks) — each read at once: the answers and the catalog are those of the
// uncached store, and the documents are visited once (cx-platform-store#109 done-when 1, 2)
fn test_col_cache_puts_of_every_kind_answer_as_the_uncached_store() {
	plain := cc_open('mem://cc-pk-plain', '')
	cc := cc_open('mem://cc-pk', '100000000')
	cc_fill(plain, cc, 30)
	// products has no row yet: the first statement that names it is its path's one visit
	qs := [cc_q4, cc_q1, cc_q_all, cc_q_cols, 'SELECT count(*) AS n FROM orders',
		'SELECT count(*) AS n FROM customers', 'SELECT count(*) AS n FROM products']
	for q in qs {
		assert cc_sql(cc, q) == cc_sql(plain, q), q
	}
	v0, d0 := cc_visits(cc)
	mut docs := 0
	steps := [
		'[orders id=31 customer_id=2 total=5 paid=true]',
		'[orders id=32 customer_id=3 total=6 paid=false note="late"]',
		'[orders id=33 customer_id=4]',
		'[products id=1 price=2.5]',
		'[products id=2 price=3 name="p2"]',
		'[customers id=21 name="c21" city="t9" vip=true]',
	]
	for d in steps {
		cc_put(plain, d)
		cc_put(cc, d)
		docs++
		for q in qs {
			assert cc_sql(cc, q) == cc_sql(plain, q), 'after ${d}: ${q}'
		}
		v, n := cc_visits(cc)
		assert v == v0 && n - d0 == docs, 'after ${d}: ${v - v0} more visits, ${n - d0} documents decoded for ${docs} put'
	}
	assert cc_sql(cc, cc_q_cols).contains('note'), 'the new column is in the catalog'
	// a new root name of a flat store is a new table: its kept list holds its rows from the
	// first put on (cx-platform-store#109: store_col_delta_test.v read it empty)
	for d in ['[returns id=1 order_id=31 amount=5]', '[returns id=2 order_id=32 amount=7]'] {
		cc_put(plain, d)
		cc_put(cc, d)
		docs++
		q := 'SELECT count(*) AS n, sum(amount) AS a FROM returns'
		assert cc_sql(cc, q) == cc_sql(plain, q), 'after ${d}: ${q}'
		v, n := cc_visits(cc)
		assert v == v0 && n - d0 == docs, 'after ${d}: ${v - v0} more visits, ${n - d0} documents decoded for ${docs} put'
	}
	// many puts, read after each 5,000: the tail joins the sealed chunks more than once
	for i in 0 .. 40000 {
		d := '[orders id=${1000 + i} customer_id=${i % 20 + 1} total=${i % 900} paid=${i % 2 == 0}]'
		cc_put(plain, d)
		cc_put(cc, d)
		docs++
		if i % 5000 == 4999 {
			assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4), 'after ${i + 1} puts'
		}
	}
	assert cc_sql(cc, 'SELECT count(*) AS n, sum(total) AS t FROM orders') == cc_sql(plain, 'SELECT count(*) AS n, sum(total) AS t FROM orders')
	v, n := cc_visits(cc)
	assert v == v0 && n - d0 == docs, 'after 40,000 puts: ${v - v0} more visits, ${n - d0} documents decoded for ${docs} put'
	ms := store_for_guard(cc) or { panic('no store') }
	src := ms.col_cache.srcs['//orders'] or { panic('orders is not kept') }
	l := src.list.shaped_record_list() or { panic('not a list') }
	assert l.len() == 40033 && l.chunks.len <= 12, 'orders: ${l.len()} rows in ${l.chunks.len} chunks'
	rs := ms.col_cache.srcs['//returns'] or { panic('returns is not kept') }
	rl := rs.list.shaped_record_list() or { panic('not a list') }
	assert rl.len() == 2, 'returns: ${rl.len()} rows kept'
}

fn test_col_cache_follows_puts_and_deletes() {
	plain := cc_open('mem://cc-pd-plain', '')
	cc := cc_open('mem://cc-pd', '100000000')
	hs := cc_fill(plain, cc, 60)
	assert cc_sql(cc, cc_q1) == cc_sql(plain, cc_q1)
	cc_put(plain, '[orders id=61 customer_id=3 total=999999 paid=true]')
	cc_put(cc, '[orders id=61 customer_id=3 total=999999 paid=true]')
	got := cc_sql(cc, cc_q1)
	assert got == cc_sql(plain, cc_q1)
	assert got.contains('[row id=61 '), got
	cc_delete(plain, hs[4])
	cc_delete(cc, hs[4])
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
}

// the cold tier: a checkpoint, a delete of a cold document, a second checkpoint
fn test_col_cache_follows_a_cold_tier() {
	base := os.join_path(os.temp_dir(), 'cx_cc_cold_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := cc_open('file://${base}/plain', '')
	cc := cc_open('file://${base}/cc', '100000000')
	mut ms := store_for_guard(cc) or { panic('no store') }
	ms.refs_floor = 2
	hs := cc_fill(plain, cc, 40)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }, 'the flush made a cold tier'
	want := cc_sql(plain, cc_q4)
	assert cc_sql(cc, cc_q4) == want
	assert cc_sql(cc, cc_q4) == want
	cc_delete(plain, hs[3])
	cc_delete(cc, hs[3])
	got := cc_sql(cc, cc_q4)
	assert got == cc_sql(plain, cc_q4) && got != want
	for i in 41 .. 61 {
		d := '[orders id=${i} customer_id=${i % 20 + 1} total=${i} paid=true]'
		cc_put(plain, d)
		cc_put(cc, d)
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
}

// a refs checkpoint replaces the cold stack and changes no document: what the visit kept
// stands across it — puts, a checkpoint, a read, again and again, and the documents are
// visited once (cx-platform-store#109 slice K). Red before the slice: every checkpoint made
// the next statement visit every document.
fn test_col_cache_a_checkpoint_keeps_the_visit() {
	base := os.join_path(os.temp_dir(), 'cx_cc_ckpt_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := cc_open('file://${base}/plain', '')
	cc := cc_open('file://${base}/cc', '100000000')
	mut ms := store_for_guard(cc) or { panic('no store') }
	ms.refs_floor = 2
	cc_fill(plain, cc, 40)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil }, 'the flush made a cold tier'
	qs := [cc_q4, cc_q1, cc_q_all, cc_q_cols]
	for q in qs {
		assert cc_sql(cc, q) == cc_sql(plain, q), q
	}
	v0, d0 := cc_visits(cc)
	mut stacks := 0
	mut puts := 0
	mut last := voidptr(ms.cold)
	for round in 0 .. 6 {
		for i in 0 .. 4 {
			id := 100 + round * 10 + i
			d := '[orders id=${id} customer_id=${id % 20 + 1} total=${id} paid=true]'
			cc_put(plain, d)
			cc_put(cc, d)
			puts++
			// a put's own flush makes the checkpoint when the refs outgrew the floor
			if voidptr(ms.cold) != last {
				stacks++
				last = voidptr(ms.cold)
			}
		}
		if round % 2 == 0 {
			// read before the checkpoint: the puts are applied, then carried over
			assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4), 'round ${round} before the checkpoint'
		}
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		if voidptr(ms.cold) != last {
			stacks++
			last = voidptr(ms.cold)
		}
		for q in qs {
			assert cc_sql(cc, q) == cc_sql(plain, q), 'round ${round} after the checkpoint: ${q}'
		}
	}
	v1, d1 := cc_visits(cc)
	println('a checkpoint keeps the visit: ${stacks} new cold stacks over 6 rounds, ${v1 - v0} more visits, ${d1 - d0} documents decoded for ${puts} put')
	assert stacks >= 3, 'the rounds made ${stacks} checkpoints: the test cannot tell'
	assert v1 == v0 && d1 - d0 == puts, 'across ${stacks} checkpoints: ${v1 - v0} more visits, ${d1 - d0} documents decoded for ${puts} put'
}

// memory only: the store's files and their bytes are those of a store without it
fn test_col_cache_writes_nothing() {
	base := os.join_path(os.temp_dir(), 'cx_cc_files_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	cc := cc_open('file://${base}/s', '100000000')
	cc_fill(cc_open('mem://cc-files-plain', ''), cc, 30)
	before := cc_files('${base}/s')
	cc_sql(cc, cc_q4)
	cc_sql(cc, cc_q1)
	cc_sql(cc, cc_q4)
	assert cc_files('${base}/s') == before
}

fn cc_files(dir string) map[string]u64 {
	mut out := map[string]u64{}
	mut todo := [dir]
	for todo.len > 0 {
		d := todo.pop()
		for e in os.ls(d) or { []string{} } {
			p := os.join_path(d, e)
			if os.is_dir(p) {
				todo << p
			} else {
				out[p] = os.file_size(p)
			}
		}
	}
	return out
}

// at most BYTES: a cap below one source's columns keeps nothing and answers right
fn test_col_cache_holds_at_most_its_bytes() {
	plain := cc_open('mem://cc-cap-plain', '')
	cc := cc_open('mem://cc-cap', '64')
	cc_fill(plain, cc, 200)
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
	assert cc_sql(cc, cc_q4) == cc_sql(plain, cc_q4)
	h, _, b := cc_counts(cc)
	assert h == 0 && b <= 64, 'col-cache=64 held ${b} bytes, hits ${h}'
	// the visit kept nothing; the store's documents unchanged, it is not made again
	v, _ := cc_visits(cc)
	assert v == 1, 'col-cache=64: visits ${v}'
}

fn test_col_cache_option_values() {
	h := cc_open('mem://cc-zero', '0')
	a, b, c := cc_counts(h)
	assert a == -1 && b == -1 && c == -1, 'col-cache=0 keeps no cache'
	bad := cc_open('mem://cc-bad', '')
	for v in ['-1', 'x', '1.5', '12mb', '99999999999999999999'] {
		e := store_col_cache_apply(bad, v) or { panic('col-cache=${v} was taken') }
		assert render_canonical(e).contains('CXER0108'), 'col-cache=${v}: ${render_canonical(e)}'
	}
}

// status names the option and what it holds; a store without it names none
fn test_status_names_the_col_cache() {
	plain := cc_open('mem://cc-st-plain', '')
	cc := cc_open('mem://cc-st', '5000000')
	cc_fill(plain, cc, 20)
	cc_sql(plain, cc_q4)
	cc_sql(cc, cc_q4)
	ps := cc_status(plain)
	assert !ps.contains('col-cache='), ps
	_, _, held := cc_counts(cc)
	cs := cc_status(cc)
	assert cs.contains('col-cache=5000000 col-cached-bytes=${held} col-cached-sources=2'), cs
}

// cx-platform-store#93 (RULING ONE-ENGINE-93): a whole-table aggregate on a cached table — the
// statement the bar's harness asks first, `SELECT count(*) FROM orders` — runs on the column
// engine as a join does. It translates to `[group-by 0]`; while the grouped pass took no constant
// key the walker built a record a row and held the list as the one group (1,000,000 rows: 120 ms
// and ~80 MB left resident, the bar's standing 157 MB). The rows are the uncached store's.
fn test_a_whole_table_aggregate_runs_on_the_column_engine() {
	plain := cc_open('mem://cc-agg-plain', '')
	cc := cc_open('mem://cc-agg', '100000000')
	cc_fill(plain, cc, 200)
	for sq in ['SELECT count(*) FROM orders', 'SELECT count(*), sum(total) FROM orders',
		'SELECT count(*) FROM orders WHERE total > 400'] {
		want := cc_sql(plain, sq)
		cc_sql(cc, sq) // the visit, when it is the first
		r0 := g_fused_runs
		assert cc_sql(cc, sq) == want, sq
		assert g_fused_runs > r0, '${sq}: no fused pass took it (the walker ran a record a row)'
	}
}

// the interim path is gone: `sql-columns` (the open-opt and the mount attribute share this
// answer) is refused by name and says what replaces it
fn test_sql_columns_is_retired_by_name() {
	e := render_canonical(store_sql_columns_retired('true'))
	assert e.contains('CXER0108') && e.contains('sql-columns is retired') && e.contains('col-cache=BYTES'), e
}

// cx-platform-store#98, kept on the one engine path: a sum past i64's range answers as the
// uncached store answers it (a value or a refusal), whichever way the grouped pass folds — the
// scan's int fold declines past the range and the comprehension answers
fn cc_sql_any(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		return 'error: ${err}'
	}
	return render_canonical(r)
}

fn test_a_sum_past_the_int_range_answers_as_the_uncached_store() {
	plain := cc_open('mem://cc-big-plain', '')
	cc := cc_open('mem://cc-big', '100000000')
	for h in [plain, cc] {
		cc_put(h, '[big id=1 g=1 v=4611686018427387904]')
		cc_put(h, '[big id=2 g=1 v=4611686018427387904]')
		cc_put(h, '[big id=3 g=2 v=-4611686018427387904]')
		cc_put(h, '[big id=4 g=2 v=-4611686018427387905]')
		cc_put(h, '[big id=5 g=3 v=7]')
		for i in 6 .. 206 {
			cc_put(h, '[big id=${i} g=${i % 3 + 1} v=${i}]')
		}
	}
	for sq in [
		'SELECT b.g, sum(b.v) FROM big b WHERE b.g = 3 GROUP BY b.g',
		'SELECT sum(b.v) FROM big b WHERE b.g = 1',
		'SELECT b.g, count(*), sum(b.v) FROM big b GROUP BY b.g ORDER BY b.g',
		'SELECT sum(b.v) FROM big b WHERE b.g = 2',
		'SELECT count(*), sum(b.v) FROM big b',
	] {
		got := cc_sql_any(cc, sq)
		want := cc_sql_any(plain, sq)
		assert got == want, '${sq}\n  col-cache: ${got}\n  uncached:  ${want}'
	}
}

// cx-platform-store#108 slice W (DESIGN-108, store.md §6.6a): `col-warm=true` makes the one
// visit when the mount opens — the catalog summary and, with `col-cache=BYTES`, the column
// lists of a flat store's root tables — so the first catalog statement and the first
// count(*) of each table through the wire's pg_run make no visit and decode no document.
fn cw_reopen_dir(tag string) string {
	base := os.join_path(os.temp_dir(), 'cx_cw_${tag}_${os.getpid()}')
	os.rmdir_all(base) or {}
	h := cc_open('file://${base}/s', '')
	for i in 1 .. 11 {
		cc_put(h, '[customers id=${i} name="c${i}" city="t${i % 4}"]')
	}
	for i in 1 .. 31 {
		cc_put(h, '[orders id=${i} customer_id=${i % 10 + 1} total=${i * 3}]')
	}
	for i in 1 .. 6 {
		cc_put(h, '[products id=${i} sku="p${i}"]')
	}
	store_stdlib_builtin_inner('store-close', [h]) or { panic('close') }
	return base
}

fn cw_pg(h cx.Node, q string) []string {
	mut s := PgSession{
		local: h
	}
	rows, _, _, perr := pg_run(mut s, q, []?string{}, []int{})
	if m := perr {
		panic('${q}: ${m.bytestr()}')
	}
	return rows.map(render_canonical(it))
}

fn test_col_warm_visits_at_the_open_and_the_first_statements_are_hits() {
	base := cw_reopen_dir('a')
	defer {
		os.rmdir_all(base) or {}
	}
	caps_set_all()
	h := svc_open_mount(StoreMount{
		name:      's'
		url:       'file://${base}/s'
		col_cache: '100000000'
		col_warm:  'true'
	})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	v0, d0 := cc_visits(h)
	assert v0 == 1 && d0 == 45, 'after the open: visits ${v0} decoded ${d0}'
	line := svc_col_warm_line('s', h) or { panic('no col-warm line') }
	assert line.starts_with('col-warm s: 45 documents, 3 tables, '), line
	assert line.ends_with(' ms') && line.contains(' bytes kept, '), line
	cat := cw_pg(h, "SELECT table_name FROM information_schema.tables WHERE table_schema = 'public'")
	assert cat.len == 3, 'catalog: ${cat}'
	for t in ['customers', 'orders', 'products'] {
		r := cw_pg(h, 'SELECT count(*) FROM ${t}')
		assert r.len == 1, '${t}: ${r}'
	}
	hits, _, _ := cc_counts(h)
	v1, d1 := cc_visits(h)
	assert v1 == 1 && d1 == 45 && hits == 3, 'after the statements: visits ${v1} decoded ${d1} hits ${hits}'
}

// without col-cache the open builds the catalog summary alone; a bad value or a store the
// visit cannot read refuses the mount by name; off (or absent) it visits nothing
fn test_col_warm_summary_alone_and_option_values() {
	base := cw_reopen_dir('b')
	defer {
		os.rmdir_all(base) or {}
	}
	caps_set_all()
	h := svc_open_mount(StoreMount{
		name:     's'
		url:      'file://${base}/s'
		col_warm: 'true'
	})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	ms := store_for_guard(h) or { panic('no store') }
	assert ms.sql_cat != unsafe { nil } && ms.sql_cat.set.same_set(store_doc_set(ms)), 'the summary is kept at the open'
	line := svc_col_warm_line('s', h) or { panic('no col-warm line') }
	assert line.starts_with('col-warm s: 45 documents, 0 tables, 0 bytes kept, '), line
	store_stdlib_builtin_inner('store-close', [h]) or {}
	off := svc_open_mount(StoreMount{
		name:      's'
		url:       'file://${base}/s'
		col_cache: '100000000'
		col_warm:  'false'
	})
	assert !is_err_value(off)
	v, _ := cc_visits(off)
	assert v == 0, 'col-warm=false: visits ${v}'
	if _ := svc_col_warm_line('s', off) {
		assert false, 'col-warm=false prints no line'
	}
	bad := cc_open('mem://cw-bad', '')
	for bv in ['yes', '1', 'x', 'TRUE '] {
		e := store_col_warm_apply(bad, bv) or { panic('col-warm=${bv} was taken') }
		assert render_canonical(e).contains('CXER0108') && render_canonical(e).contains('col-warm'), 'col-warm=${bv}: ${render_canonical(e)}'
	}
	e := svc_open_mount(StoreMount{
		name:     'm'
		url:      'mem://cw-bad-mount'
		col_warm: 'on'
	})
	assert is_err_value(e) && render_canonical(e).contains('col-warm'), render_canonical(e)
}

// the open-opt: store-open-opts {col-cache: BYTES, col-warm: true}
fn test_col_warm_open_opt() {
	base := cw_reopen_dir('c')
	defer {
		os.rmdir_all(base) or {}
	}
	caps_set_all()
	opts := cx.mk_map([cx.mk_entry('col-cache', cx.mk_string('100000000')),
		cx.mk_entry('col-warm', cx.mk_string('true'))])
	h := store_stdlib_builtin_inner('store-open-opts', [store_str('file://${base}/s'), opts]) or {
		panic('open-opts')
	}
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	v, d := cc_visits(h)
	assert v == 1 && d == 45, 'open-opt: visits ${v} decoded ${d}'
}

// cx-platform-store#111 (DESIGN-111 slice S1): a refs-set that replaces a live key's root (a
// ref advance) changes the document at that key in place. What the visit kept — the kept
// lists, the catalog summary, the standing visit — and the doc-cache's sources and nodes are
// kept for the keys alone, so each must be dropped by the replacement: the next statement
// visits every document once and answers the new document, as a store with no cache does on
// the same documents; the same root set again drops nothing. Red before slice S2: the kept
// state answered the old document with no visit.
fn co_root(h cx.Node, key string) []u8 {
	mut ms := store_for_guard(h) or { panic('no store') }
	store_lock_enter(mut ms)
	r := (store_root(ms, key) or { panic('no root of ${key}') }).clone()
	store_lock_exit(mut ms)
	return r
}

// a root no live key holds: the document put, its root copied, the document deleted (its
// objects stay), as store_col_delta_test.v's overwrite probe makes it
fn co_spare_root(h cx.Node, text string) []u8 {
	k := cc_put(h, text)
	r := co_root(h, k)
	cc_delete(h, k)
	return r
}

fn co_advance(h cx.Node, key string, root []u8) {
	mut ms := store_for_guard(h) or { panic('no store') }
	store_ref_advance_local(mut ms, key, root)
}

const co_qs = [cc_q_all, 'SELECT count(*) AS n, sum(total) AS t FROM orders', cc_q_cols]

// the statements on the cached store and on the store with no cache: the SELECT, the
// count(*), the catalog summary (information_schema.columns), each named by `what`
fn co_check(plain cx.Node, cc cx.Node, what string) {
	assert cc_sql(cc, co_qs[0]) == cc_sql(plain, co_qs[0]), '${what}: the kept SELECT answers the old document'
	assert cc_sql(cc, co_qs[1]) == cc_sql(plain, co_qs[1]), '${what}: the kept count(*) answers the old document'
	assert cc_sql(cc, co_qs[2]) == cc_sql(plain, co_qs[2]), '${what}: the catalog summary answers the old document'
}

// one replacement on both stores, then its statements: +1 visit on the first, +0 on the next
fn co_replace(plain cx.Node, cc cx.Node, key string, pr []u8, cr []u8, what string, visits int) {
	co_check(plain, cc, 'before ${what}')
	v0, _ := cc_visits(cc)
	co_advance(plain, key, pr)
	co_advance(cc, key, cr)
	co_check(plain, cc, what)
	v1, _ := cc_visits(cc)
	assert v1 - v0 == visits, '${what}: visits +${v1 - v0} (want +${visits})'
	co_check(plain, cc, '${what}, the statement after')
	v2, _ := cc_visits(cc)
	assert v2 == v1, '${what}, the statement after: visits +${v2 - v1} (want +0)'
}

fn test_col_overwrite_ref_advance() {
	base := os.join_path(os.temp_dir(), 'cx_cc_over_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := cc_open('file://${base}/plain', '')
	cc := cc_open('file://${base}/cc', '100000000')
	if e := store_doc_cache_apply(cc, '100000') {
		panic('doc-cache: ${render_canonical(e)}')
	}
	mut pms := store_for_guard(plain) or { panic('no store') }
	mut ms := store_for_guard(cc) or { panic('no store') }
	hs := cc_fill(plain, cc, 60)
	ka := hs[10]
	// the kept count(*) + SELECT + the summary: the one visit
	co_check(plain, cc, 'the first statements')
	v, _ := cc_visits(cc)
	assert v == 1, 'the first statements: visits ${v}'
	// the doc-cache: a source and A's node kept before the overwrite
	src0 := store_source_cached(cc, '//orders') or { panic('source') }
	assert render_canonical(src0) == render_canonical(store_source([plain, store_str('//orders')]) or {
		panic('source')
	})
	store_doc_node_read(ms, ka) or { panic('node ${ka}: ${err.msg()}') }
	// (a) a hot document key advanced to another document's root
	assert ka in ms.obj_roots && ms.cold == unsafe { nil }, 'precondition: ${ka} is a hot key'
	c := '[orders id=99999 customer_id=2 total=1 paid=true note="over"]'
	co_replace(plain, cc, ka, co_spare_root(plain, c), co_spare_root(cc, c), 'overwrite', 1)
	src1 := store_source_cached(cc, '//orders') or { panic('source') }
	assert render_canonical(src1) == render_canonical(store_source([plain, store_str('//orders')]) or {
		panic('source')
	}), 'overwrite: the doc-cache source answers the old document'
	n1 := store_doc_node_read(ms, ka) or { panic('node ${ka}: ${err.msg()}') }
	assert render_canonical(n1) == render_canonical(store_doc_node(pms, ka) or {
		panic('node ${ka}: ${err.msg()}')
	}), 'overwrite: the doc-cache node is the old document'
	// (b) a cold key after a checkpoint: the override branch
	pms.refs_floor = 2
	ms.refs_floor = 2
	store_cxpack_flush(mut pms) or { panic('flush: ${err.msg()}') }
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.cold != unsafe { nil } && pms.cold != unsafe { nil }, 'the flush made a cold tier'
	// the floor back: the spare roots' puts below stay hot (their own flush does not checkpoint)
	pms.refs_floor = 0
	ms.refs_floor = 0
	kb := hs[40]
	assert kb !in ms.obj_roots && ms.cold.doc_has(kb), 'precondition: ${kb} is a cold key'
	b := '[orders id=88888 customer_id=3 total=2 paid=false]'
	co_replace(plain, cc, kb, co_spare_root(plain, b), co_spare_root(cc, b),
		'overwrite of a cold key', 1)
	// (c) a named ref (not a tagged address) advanced to root 1, then to root 2
	kn := 'cc-over-named-ref'
	e1 := '[orders id=77701 customer_id=4 total=3 paid=true]'
	e2 := '[orders id=77702 customer_id=5 total=4 paid=false]'
	p1, c1 := co_spare_root(plain, e1), co_spare_root(cc, e1)
	p2, c2 := co_spare_root(plain, e2), co_spare_root(cc, e2)
	co_advance(plain, kn, p1)
	co_advance(cc, kn, c1)
	co_check(plain, cc, 'a named ref set to root 1')
	co_replace(plain, cc, kn, p2, c2, 'overwrite of a named ref', 1)
	// (d) the same root again: nothing is replaced, nothing visits
	co_replace(plain, cc, kn, p2, c2, 'the same root again', 0)
	co_replace(plain, cc, kb, co_root(plain, kb), co_root(cc, kb),
		'the same root again (cold key)', 0)
}

// cx-platform-store#111 slice S5a (VIEW-PROBE): a read-only handle's head-fresh reopen
// (stdlib_journal.v, store_swap_read_view under the lock) swaps in a view that holds the same
// keys in the same hot order where one key's root differs (a ref the writer advanced). The
// handle's col-cache and doc-cache stay with it: the next statement must visit once and answer
// the new view, as a store with no cache on the same documents does. Prints one
// 'VIEW-PROBE EQUAL' or 'VIEW-PROBE UNEQUAL: <kept> | <fresh>' line per read before it asserts.
fn vp_line(what string, kept string, fresh string) string {
	if kept == fresh {
		return 'VIEW-PROBE ${what} EQUAL'
	}
	return 'VIEW-PROBE ${what} UNEQUAL: ${kept} | ${fresh}'
}

fn test_col_view_swap_replaced() {
	base := os.join_path(os.temp_dir(), 'cx_cc_view_${os.getpid()}')
	defer {
		os.rmdir_all(base) or {}
	}
	plain := cc_open('mem://cc-view-plain-${os.getpid()}', '')
	cc := cc_open('file://${base}/cc', '100000000')
	if e := store_doc_cache_apply(cc, '100000') {
		panic('doc-cache: ${render_canonical(e)}')
	}
	// the new view: a second store with the same documents in the same order
	nv := cc_open('file://${base}/nv', '')
	spare := cc_open('mem://cc-view-spare-${os.getpid()}', '')
	hs := cc_fill(plain, cc, 60)
	cc_fill(nv, spare, 60)
	mut ms := store_for_guard(cc) or { panic('no store') }
	mut nms := store_for_guard(nv) or { panic('no store') }
	ka := hs[10]
	assert ms.cold == unsafe { nil } && nms.cold == unsafe { nil }, 'precondition: hot only'
	// the kept statements, the doc-cache source and A's node, before the swap
	co_check(plain, cc, 'the first statements')
	v0, _ := cc_visits(cc)
	store_source_cached(cc, '//orders') or { panic('source') }
	store_doc_node_read(ms, ka) or { panic('node ${ka}: ${err.msg()}') }
	// the writer advanced A to another document's root (on the new view and the plain store)
	c := '[orders id=99999 customer_id=2 total=1 paid=true note="view"]'
	co_advance(plain, ka, co_spare_root(plain, c))
	co_advance(nv, ka, co_spare_root(nv, c))
	assert ms.doc_order == nms.doc_order, 'precondition: the same keys in the same order'
	// the head-fresh reopen's swap, as stdlib_journal.v makes it
	store_lock_enter(mut ms)
	store_swap_read_view(mut ms, mut nms)
	store_lock_exit(mut ms)
	mut lines := []string{}
	for i, q in co_qs {
		lines << vp_line('sql ${i}', cc_sql(cc, q), cc_sql(plain, q))
	}
	v1, _ := cc_visits(cc)
	src := render_canonical(store_source_cached(cc, '//orders') or { panic('source') })
	lines << vp_line('doc-cache source', src, render_canonical(store_source([plain, store_str('//orders')]) or {
		panic('source')
	}))
	pms := store_for_guard(plain) or { panic('no store') }
	n1 := render_canonical(store_doc_node_read(ms, ka) or { panic('node ${ka}: ${err.msg()}') })
	lines << vp_line('doc-cache node', n1, render_canonical(store_doc_node(pms, ka) or {
		panic('node ${ka}: ${err.msg()}')
	}))
	for i, q in co_qs {
		lines << vp_line('sql ${i} after', cc_sql(cc, q), cc_sql(plain, q))
	}
	v2, _ := cc_visits(cc)
	for l in lines {
		println(l)
	}
	equal := lines.all(it.ends_with(' EQUAL'))
	println('VIEW-PROBE ${if equal { 'EQUAL' } else { 'UNEQUAL' }} visits +${v1 - v0} then +${v2 - v1}')
	assert lines[0].ends_with(' EQUAL'), 'view swap: the kept SELECT answers the old view'
	for l in lines {
		assert l.ends_with(' EQUAL'), 'view swap: ${l}'
	}
	assert v1 - v0 == 1, 'view swap: visits +${v1 - v0} (want +1)'
	assert v2 == v1, 'view swap, the statement after: visits +${v2 - v1} (want +0)'
}
