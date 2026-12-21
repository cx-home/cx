module store

// cx-platform-store#171 piece B: the bar row of cx-platform-store#93 read the serving process's
// collector heap 52 MB larger after store#112 slice K (b2f8880d): the column cache's visit kept
// each row's document key as its 32-byte digest (ColFill.kd), 32 MB for the bar's 1,000,000
// orders, though only the kept-list seek (store_colseek_keys) and a delete's refill (key_at)
// read it and none of the bar's statements does. The visit now keeps no digest; the first seek
// fills them from the records' stored digests and the hot keys (no document read), so a seek
// (an UPDATE's finder) answers as before: the visit is not made again, one document is decoded.
import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

const kd171_docs = 6_000
const kd171_batch = 2_000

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

fn kd171_put(h cx.Node, from int, n int) {
	mut docs := []cx.Node{cap: n}
	for i in from .. from + n {
		d := cx.parse('[orders id=${i} total=${(i * 13) % 900} paid=true]') or { panic(err) }
		docs << d.elements[0]
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs)]) or { panic('put-docs') }
	assert !is_err_value(r), render_canonical(r)
}

fn kd171_pg(h cx.Node, q string) []string {
	mut s := PgSession{
		local: h
	}
	rows, _, _, perr := pg_run(mut s, q, []?string{}, []int{})
	if m := perr {
		panic('${q}: ${m.bytestr()}')
	}
	return rows.map(render_canonical(it))
}

fn kd171_write(h cx.Node, q string) string {
	mut s := PgSession{
		local: h
	}
	tag, perr := pg_write(mut s, q, []?string{}, []int{})
	if m := perr {
		return 'refused: ${m.bytestr()}'
	}
	return tag
}

fn kd171_fill(ms &MemStore, name string) &ColFill {
	st := unsafe { ms.col_stand }
	assert st != unsafe { nil }, 'the visit stands'
	for t in st.v.fills {
		if t.name == name && t.ok {
			return t
		}
	}
	panic('no kept list of ${name}')
}

fn test_a_visit_keeps_no_key_digests_and_the_first_seek_fills_them_171() {
	$if windows {
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_kd171_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	assert !is_err_value(h), render_canonical(h)
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	ms.refs_floor = 4
	for b in 0 .. kd171_docs / kd171_batch {
		kd171_put(h, b * kd171_batch, kd171_batch)
	}
	for _ in 0 .. 8 {
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		if ms.obj_roots.len == 0 {
			break
		}
	}
	assert ms.cold != unsafe { nil }, 'the refs checkpoint made a cold tier'
	// one document put after the flush: a hot key the seek's fill reads by its key
	kd171_put(h, 900_001, 1)
	if e := store_col_cache_apply(h, '400000000') {
		panic('col-cache: ${render_canonical(e)}')
	}
	n := kd171_pg(h, 'SELECT count(*) AS n FROM orders')
	assert n.len == 1 && n[0].contains('${kd171_docs + 1}'), 'count: ${n}'
	f := kd171_fill(ms, 'orders')
	assert f.ids.len == kd171_docs + 1, 'the kept list holds ${f.ids.len} rows'
	// the visit kept no digest (red: 32 bytes a row, 192,032 bytes here)
	assert f.kd.len == 0, 'the visit kept ${f.kd.len} bytes of key digests for ${f.ids.len} rows'
	cc := unsafe { ms.col_cache }
	v0 := cc.visits
	s0 := cc.seek_decoded
	// a cold document and the hot one, each sought by an UPDATE's finder (a SELECT answers from
	// the kept columns): one document decoded, no visit
	assert kd171_write(h, 'UPDATE orders SET total = 1 WHERE id = 17') == 'UPDATE 1'
	assert cc.visits == v0, 'the seek made ${cc.visits - v0} visits'
	assert cc.seek_decoded - s0 == 1, 'the seek decoded ${cc.seek_decoded - s0} documents'
	assert kd171_write(h, 'UPDATE orders SET total = 2 WHERE id = 900001') == 'UPDATE 1'
	assert cc.visits == v0, 'the second seek made ${cc.visits - v0} visits'
	assert cc.seek_decoded - s0 == 2, 'the two seeks decoded ${cc.seek_decoded - s0} documents'
	r := kd171_pg(h,
		'SELECT id, total FROM orders WHERE id = 17 OR id = 900001 OR id = 18 ORDER BY id')
	assert r.len == 3 && r[0].contains('total=1]') && r[1].contains('total=${(18 * 13) % 900}]')
		&& r[2].contains('total=2]'), 'the rows after the two UPDATEs: ${r}'
	g := kd171_fill(ms, 'orders')
	assert g.kd.len == g.ids.len * 32 && !g.keyless, 'after the seek: ${g.kd.len} digest bytes for ${g.ids.len} rows, keyless ${g.keyless}'
}
