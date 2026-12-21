module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import time

// store_pgwire_bind_run_test.v — cx-platform-store#103 piece C `bind-then-run`
// (design issuecomment-7352913478). A wire session's read binds its sources
// under the mount's op lock (one document set for every source of the
// statement) and, when every source is then a bound column list, RUNS outside
// it: a second session's short read answers while a long column-path
// statement still runs. Red before the piece: pg_run held the op lock across
// the whole run, so session 2's count(*) waited for session 1's join.
//
// Two sessions in one process (the lock is the MemStore's, the same one the
// listener's session threads take); the statements go through pg_run, the
// function both the simple and the extended protocol call. Session 1's run reads
// column lists the col-cache keeps: their buffers are the collector's (sealed,
// never freed by hand), so a list the cache drops meanwhile (ColCache.keep's
// eviction, ColFill.drop) stays whole for as long as the run references it —
// nothing is pinned.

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

struct PbrAnswer {
	rows  []string
	err   string
	start i64 // ns, monotonic
	end   i64
}

fn pbr_run(h cx.Node, q string) PbrAnswer {
	mut s := PgSession{
		local: h
	}
	start := i64(time.sys_mono_now())
	rows, _, _, perr := pg_run(mut s, q, []?string{}, []int{})
	end := i64(time.sys_mono_now())
	mut e := ''
	if m := perr {
		e = m.bytestr()
	}
	return PbrAnswer{
		rows:  rows.map(render_canonical(it))
		err:   e
		start: start
		end:   end
	}
}

fn pbr_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

// the join is made long by its keys: `gK` takes K distinct values over each
// table's n rows, so the join answers n*n/K pairs; the smallest K whose join
// runs over 1.5 s on this box is the long statement
const pbr_n = 3000
const pbr_ks = [1000, 300, 100, 30, 10, 3, 1]

fn pbr_join(k int) string {
	return 'SELECT count(*) AS n, sum(o.total) AS t FROM orders o JOIN customers c ON c.g${k} = o.g${k}'
}

fn test_a_short_read_answers_while_a_column_path_join_runs() {
	caps_set_all()
	h := store_open_impl('mem://pbr-a', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_col_cache_apply(h, '400000000') {
		panic('col-cache: ${render_canonical(e)}')
	}
	for i in 0 .. pbr_n {
		mut gs := ''
		for k in pbr_ks {
			gs += ' g${k}=${i % k}'
		}
		pbr_put(h, '[customers id=${i} name="c${i}"${gs}]')
		pbr_put(h, '[orders id=${i} total=${(i * 37) % 900}${gs}]')
	}
	// the first statement visits the documents and fills the col-cache for both
	// tables: every later statement here is a column-path statement on cached lists
	warm := pbr_run(h, 'SELECT count(*) AS n FROM customers')
	assert warm.err == '' && warm.rows.len == 1, 'warm: ${warm.err} ${warm.rows}'
	mut q := ''
	mut alone := i64(0)
	for k in pbr_ks {
		a := pbr_run(h, pbr_join(k))
		assert a.err == '', '${pbr_join(k)}: ${a.err}'
		alone = a.end - a.start
		q = pbr_join(k)
		if alone > 1_500_000_000 {
			break
		}
	}
	assert alone > 1_500_000_000, 'no join ran over 1.5 s alone (${alone / 1_000_000} ms): the test cannot tell'
	// the statement runs on the column path (explain names no declined source)
	ex := render_canonical(store_explain_query([h, cx.mk_string(q)]))
	assert ex.contains('column-scan') && !ex.contains('[declined'), 'the long statement is a column-path join: ${ex}'
	want1 := pbr_run(h, q).rows
	want2 := pbr_run(h, 'SELECT count(*) AS n FROM customers').rows
	assert want2.len == 1, 'count: ${want2}'
	// session 1: the long join; session 2: count(*) sent 200 ms later
	t1 := spawn pbr_run(h, q)
	time.sleep(200 * time.millisecond)
	a2 := pbr_run(h, 'SELECT count(*) AS n FROM customers')
	// a put between session 1's bind and its end: session 1 answers the
	// document set it bound (the put itself may wait for no read)
	pbr_put(h, '[orders id=${pbr_n} total=1 g1=0 g3=0 g10=0 g30=0 g100=0 g300=0 g1000=0]')
	a1 := t1.wait()
	assert a1.err == '' && a2.err == '', 'errors: ${a1.err} / ${a2.err}'
	assert a1.rows == want1, 'session 1 answers the documents it bound: ${a1.rows} vs ${want1}'
	assert a2.rows == want2, 'session 2: ${a2.rows} vs ${want2}'
	wait2 := (a2.end - a2.start) / 1_000_000
	run1 := (a1.end - a1.start) / 1_000_000
	println('bind-then-run: session 1 join ${run1} ms (alone ${alone / 1_000_000} ms), session 2 count(*) ${wait2} ms, answered ${(a1.end - a2.end) / 1_000_000} ms before session 1')
	assert a2.end < a1.end, 'session 2 answered after session 1 ended (waited ${wait2} ms behind a ${run1} ms join): the read held the op lock for its whole run'
	assert wait2 < 500, 'session 2 waited ${wait2} ms (bar under 500 ms)'
	// after the put, a new statement binds the new document set
	after := pbr_run(h, q)
	assert after.err == '' && after.rows != want1, 'the next statement reads the put: ${after.rows}'
}

// a statement with a source left on $store:source (the walker reads documents as it
// runs) keeps the whole-run hold, and answers as before
fn test_a_walker_source_keeps_the_whole_run_hold() {
	caps_set_all()
	h := store_open_impl('mem://pbr-w', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	pbr_put(h, '[orders id=1 total=5]')
	pbr_put(h, '[orders id=2]')
	// an element lacks `total`: the scan declines it (store_colscan_lacking), the
	// walker reads the documents over $store:source
	a := pbr_run(h, 'SELECT o.id, o.total FROM orders o ORDER BY o.id')
	assert a.err == '' && a.rows.len == 2, 'rows: ${a.err} ${a.rows}'
}

// ── cx-platform-store#108 slice L `visit-outside-hold` (DESIGN-108, issuecomment-7361323945) ──
//
// The first statement that reads a table on a document set makes the store's one visit of
// every document (store_col_cache_visit). Before the slice it ran inside the statement's
// hold of the op lock (pg_run's BIND), so every other session waited for the whole visit;
// with it the session makes the visit ahead of its hold (store_visit_ahead), in short holds,
// one visit at a time for a store.

fn pbr_visits(h cx.Node) (int, int) {
	ms := store_for_guard(h) or { panic('not an open store') }
	cc := ms.col_cache
	return cc.visits, cc.decoded
}

// pbr_forget makes the store cold: what a visit kept (the lists, the catalog summary, the
// standing visit) is gone, so the next statement visits every document. A put no longer does
// that (cx-platform-store#109): it joins what is kept.
fn pbr_forget(h cx.Node) {
	mut ms := store_for_guard(h) or { panic('not an open store') }
	store_lock_enter(mut ms)
	mut cc := ms.col_cache
	cc.srcs = map[string]ColCacheSrc{}
	cc.tried = []string{}
	cc.tried_on = DocSet{}
	// (the standing visit goes with its summary: store_col_catch_up drops it)
	ms.sql_cat = unsafe { nil }
	store_lock_exit(mut ms)
}

fn pbr_ms(a PbrAnswer) i64 {
	return (a.end - a.start) / 1_000_000
}

// pbr_cold_store is a col-cache store grown until its visit runs over 1.5 s on this box
// (the cold `count(*) FROM orders` after each 8,000 puts, the store made cold first —
// pbr_forget): (the store, its documents). `flat` false: its first document
// holds elements under its root, [orders] among them, so a visit builds the statement's own
// tables only (a root name an earlier document holds at some depth starts no table:
// https://github.com/cx-home/cx-platform-store/issues/127 F2d).
fn pbr_cold_store(url string, flat bool) (cx.Node, int) {
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_col_cache_apply(h, '400000000') {
		panic('col-cache: ${render_canonical(e)}')
	}
	mut docs := 0
	if !flat {
		pbr_put(h, '[wrap [inner x=1] [orders]]')
		docs++
	}
	mut alone := i64(0)
	for _ in 0 .. 30 {
		for i in 0 .. 4000 {
			pbr_put(h, '[customers id=${docs + i} name="c${docs + i}"]')
			pbr_put(h, '[orders id=${docs + i} total=${(i * 37) % 900}]')
		}
		docs += 8000
		pbr_forget(h)
		a := pbr_run(h, 'SELECT count(*) AS n FROM orders')
		assert a.err == '' && a.rows.len == 1, 'cold count: ${a.err} ${a.rows}'
		alone = pbr_ms(a)
		if alone > 1500 {
			break
		}
	}
	assert alone > 1500, 'no visit ran over 1.5 s (${alone} ms over ${docs} documents): the test cannot tell'
	println('visit-outside-hold: ${url} — ${docs} documents, a cold count(*) ${alone} ms')
	return h, docs
}

// done-when 4, the cold case: a table whose list is kept answers while another table's
// first read since the documents changed makes its visit. Red before the slice: session 2
// waited for session 1's whole visit behind the op lock.
fn test_a_kept_tables_read_answers_while_another_tables_cold_visit_runs() {
	caps_set_all()
	h, _ := pbr_cold_store('mem://pbr-cold-i', false)
	// cold: nothing is kept
	pbr_put(h, '[products id=0 price=1]')
	pbr_forget(h)
	// customers is visited for and kept on the present documents; orders is not
	want2 := pbr_run(h, 'SELECT count(*) AS n FROM customers')
	assert want2.err == '' && want2.rows.len == 1, 'customers: ${want2.err} ${want2.rows}'
	v0, _ := pbr_visits(h)
	t1 := spawn pbr_run(h, 'SELECT count(*) AS n FROM orders')
	time.sleep(200 * time.millisecond)
	a2 := pbr_run(h, 'SELECT count(*) AS n FROM customers')
	a1 := t1.wait()
	v1, _ := pbr_visits(h)
	want1 := pbr_run(h, 'SELECT count(*) AS n FROM orders')
	assert a1.err == '' && a2.err == '', 'errors: ${a1.err} / ${a2.err}'
	assert a1.rows == want1.rows && a2.rows == want2.rows, 'answers: ${a1.rows} ${a2.rows} vs ${want1.rows} ${want2.rows}'
	assert v1 - v0 == 1, 'session 1 made the one visit for orders: ${v1 - v0}'
	println('visit-outside-hold (i): session 1 cold count(*) ${pbr_ms(a1)} ms, session 2 count(*) of a kept table ${pbr_ms(a2)} ms, answered ${(a1.end - a2.end) / 1_000_000} ms before session 1')
	assert pbr_ms(a1) > 1000, 'session 1 was not cold (${pbr_ms(a1)} ms): the test cannot tell'
	assert a2.end < a1.end, 'session 2 answered after session 1 ended (waited ${pbr_ms(a2)} ms behind a ${pbr_ms(a1)} ms cold statement): the visit held the op lock'
	assert pbr_ms(a2) < 500, 'session 2 waited ${pbr_ms(a2)} ms (bar under 500 ms)'
}

// two cold sessions on a flat store make ONE visit between them; a put sent during a cold
// visit does not wait for it; and after a put the next statement reads the put's document
// only — the visit is continued, not made again (cx-platform-store#109 slice P).
fn test_cold_sessions_share_one_visit_and_a_put_does_not_wait_for_it() {
	caps_set_all()
	h, docs0 := pbr_cold_store('mem://pbr-cold-ii', true)
	mut docs := docs0
	want1 := pbr_run(h, 'SELECT count(*) AS n FROM orders').rows
	want2 := pbr_run(h, 'SELECT count(*) AS n FROM customers').rows
	// (a) both sessions cold: session 2 waits for session 1's visit and reads what it built
	pbr_put(h, '[products id=0 price=1]')
	docs++
	pbr_forget(h)
	v0, d0 := pbr_visits(h)
	t1 := spawn pbr_run(h, 'SELECT count(*) AS n FROM orders')
	time.sleep(200 * time.millisecond)
	a2 := pbr_run(h, 'SELECT count(*) AS n FROM customers')
	a1 := t1.wait()
	v1, d1 := pbr_visits(h)
	assert a1.err == '' && a2.err == '', 'errors: ${a1.err} / ${a2.err}'
	assert a1.rows == want1 && a2.rows == want2, 'answers: ${a1.rows} ${a2.rows} vs ${want1} ${want2}'
	println('visit-outside-hold (ii a): cold count(*) ${pbr_ms(a1)} ms and ${pbr_ms(a2)} ms, visits ${v1 - v0}, decoded ${d1 - d0} of ${docs}')
	assert v1 - v0 == 1 && d1 - d0 == docs, 'two cold sessions made ${v1 - v0} visits and decoded ${d1 - d0} documents (one visit of ${docs})'
	// (b) a put while a cold visit runs: it returns at once, and session 1 answers its count
	// (the put is of another table)
	pbr_put(h, '[products id=1 price=2]')
	docs++
	pbr_forget(h)
	t3 := spawn pbr_run(h, 'SELECT count(*) AS n FROM orders')
	time.sleep(200 * time.millisecond)
	p0 := i64(time.sys_mono_now())
	pbr_put(h, '[products id=2 price=3]')
	put_ms := (i64(time.sys_mono_now()) - p0) / 1_000_000
	docs++
	a3 := t3.wait()
	assert a3.err == '' && a3.rows == want1, 'session 1 after the put: ${a3.err} ${a3.rows} vs ${want1}'
	println('visit-outside-hold (ii b): a put during a ${pbr_ms(a3)} ms cold count(*) returned in ${put_ms} ms')
	assert pbr_ms(a3) > 1000, 'the count was not cold (${pbr_ms(a3)} ms): the test cannot tell'
	assert put_ms < 500, 'the put waited ${put_ms} ms behind the cold visit (bar under 500 ms)'
	// (c) one put, and the next statement reads that one document: no visit
	// (cx-platform-store#109 done-when 1; before the slice: one visit of every document)
	pbr_run(h, 'SELECT count(*) AS n FROM orders')
	pbr_put(h, '[products id=3 price=4]')
	docs++
	v2, d2 := pbr_visits(h)
	a4 := pbr_run(h, 'SELECT count(*) AS n FROM orders')
	v3, d3 := pbr_visits(h)
	assert a4.err == '' && a4.rows == want1, 'after a put: ${a4.err} ${a4.rows}'
	println('a put continues the visit (c): after one put the next count(*) ${pbr_ms(a4)} ms, visits ${v3 - v2}, decoded ${d3 - d2} of ${docs}')
	assert v3 - v2 == 0 && d3 - d2 == 1, 'after one put the next count(*) made ${v3 - v2} visit(s) and decoded ${d3 - d2} documents of ${docs} (the put\'s one document, no visit)'
	// (d) a put with an attribute no row had: the next catalog statement shows the column,
	// and its table's count is right — no visit (done-when 2)
	pbr_put(h, '[products id=4 price=5 colour="red"]')
	docs++
	v4, d4 := pbr_visits(h)
	a5 := pbr_run(h, "SELECT column_name FROM information_schema.columns WHERE table_name = 'products' ORDER BY ordinal_position")
	a6 := pbr_run(h, 'SELECT count(*) AS n FROM products')
	v5, d5 := pbr_visits(h)
	assert a5.err == '' && a6.err == '', 'errors: ${a5.err} / ${a6.err}'
	println('a put continues the visit (d): the catalog after a new column ${pbr_ms(a5)} ms -> ${a5.rows}; count(*) ${pbr_ms(a6)} ms -> ${a6.rows}; visits ${v5 - v4}, decoded ${d5 - d4}')
	assert a5.rows.any(it.contains('colour')), 'the new column is not in the catalog: ${a5.rows}'
	assert a6.rows.len == 1 && a6.rows[0].contains('5'), 'products: ${a6.rows}'
	assert v5 - v4 == 0 && d5 - d4 == 1, 'after a put with a new column: ${v5 - v4} visit(s), ${d5 - d4} documents decoded'
	assert pbr_ms(a4) < 500 && pbr_ms(a5) < 500, 'a statement after a put took ${pbr_ms(a4)} / ${pbr_ms(a5)} ms on a store whose visit runs over 1.5 s'
}
