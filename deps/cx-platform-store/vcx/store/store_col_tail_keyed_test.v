module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_col_tail_keyed_test.v — https://github.com/cx-home/cx-core-code/issues/334: after the
// col-cache's visit a put's row joins the kept list's tail (cx-platform-store#109), sealed anew
// for the next read. A tail sealed by a fresh builder took its rows' own keys — [_ id] for an
// order put with its id only — so the list's chunks no longer shared one key vector, every fused
// pass declined it (fj_keys) and each statement walked the table: on the 1M orders set a bare
// count(*) 0.23 s, ORDER BY customer_id LIMIT 200 1.26 s, count(*) … IS NULL 1.27 s (box-1
// ds334sr/sr2.out, store-serve's strict report). The tail is keyed on the sealed chunks' key
// vector (ColFill.tail_keyed), the lacking cells absent: the statements answer as the uncached
// store does and the column engine takes them (with cx-core-code#334's tolerant key and presence
// test for the ORDER BY and the IS NULL).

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

fn tk_open(url string, bytes string) cx.Node {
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

fn tk_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

fn tk_sql(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		panic('sql: ${err}')
	}
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

// tk_seek_decoded: the documents the kept-list seek (store_colseek.v, cx-platform-store#112 /
// #130) has decoded on `h` so far
fn tk_seek_decoded(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	cc := unsafe { ms.col_cache }
	return cc.seek_decoded
}

// tk_check: each statement of `sqs` on the col-cache store `cc` answers as the uncached store
// `plain` does, and the kept list answered it. A condition the kept-list seek can bind (a
// [not present] test under colseek_docs_max candidates) is answered by the seek on decoded rows
// before any fused pass is tried — right answer, seek_decoded grows, g_fused_runs does not
// (https://github.com/cx-home/cx-core-code/issues/334, design-core334c CORRECTION): so a
// statement passes when a fused pass took it OR the seek did. With `colseek_off` the whole list
// runs again with the seek off (g_store_colseek_off, restored after) and EVERY statement must
// take a fused pass where `need` names it (design-core334d P4 AMEND: a bar statement always, any
// other statement iff it fused on the all-carry control). Each fact is read and printed before the
// caller's one assert ([s2] lines).
fn tk_check(plain cx.Node, cc cx.Node, sqs []string, colseek_off bool, need map[string]bool, why string) []string {
	was := g_store_colseek_off
	g_store_colseek_off = colseek_off
	defer {
		g_store_colseek_off = was
	}
	arm := if colseek_off { 'seek off' } else { 'seek on' }
	mut bad := []string{}
	for sq in sqs {
		want := tk_sql(plain, sq)
		r0 := g_fused_runs
		t0 := g_fused_topn_runs
		s0 := tk_seek_decoded(cc)
		got := tk_sql(cc, sq)
		fused := g_fused_runs > r0 || g_fused_topn_runs > t0
		seek := tk_seek_decoded(cc) > s0
		println('[s2] ${arm} ${sq}: equal ${got == want} fused ${fused} seek ${seek}')
		if got != want {
			bad << '${arm} ${sq}\n  col-cache: ${got}\n  uncached:  ${want}'
		}
		if colseek_off && need[sq] && !fused {
			bad << '${arm} ${sq}: ${why}, with the kept-list seek off no fused pass took the kept list'
		} else if !colseek_off && !fused && !seek {
			bad << '${arm} ${sq}: ${why}, neither a fused pass nor the kept-list seek took the kept list'
		}
	}
	return bad
}

// tk_control: with the kept-list seek off, whether a fused pass takes each statement of `sqs` on
// `cc` while every row carries every column — the control the seek-off arm after a lacking put
// is read against ([s2] control lines)
fn tk_control(cc cx.Node, sqs []string) map[string]bool {
	was := g_store_colseek_off
	g_store_colseek_off = true
	defer {
		g_store_colseek_off = was
	}
	mut m := map[string]bool{}
	for sq in sqs {
		r0 := g_fused_runs
		t0 := g_fused_topn_runs
		tk_sql(cc, sq)
		m[sq] = g_fused_runs > r0 || g_fused_topn_runs > t0
		println('[s2] control ${sq}: fused ${m[sq]}')
	}
	return m
}

// the bar's statements (https://github.com/cx-home/cx-core-code/issues/334 done-when 1): with the
// seek off they take a fused pass after a lacking put whatever the control read
const tk_bar_statements = [
	'SELECT customer_id FROM orders ORDER BY customer_id LIMIT 20',
	'SELECT customer_id FROM orders ORDER BY customer_id DESC LIMIT 20',
	'SELECT count(*) FROM orders WHERE customer_id IS NULL',
	'SELECT count(*) FROM orders WHERE customer_id IS NOT NULL',
]

const tk_statements = [
	'SELECT count(*) FROM orders',
	'SELECT customer_id FROM orders ORDER BY customer_id LIMIT 20',
	'SELECT customer_id FROM orders ORDER BY customer_id DESC LIMIT 20',
	'SELECT count(*) FROM orders WHERE customer_id IS NULL',
	'SELECT count(*) FROM orders WHERE customer_id IS NOT NULL',
	'SELECT id FROM orders WHERE customer_id IS NULL',
]

fn test_a_put_lacking_a_column_keeps_the_kept_list_on_the_column_engine() {
	plain := tk_open('mem://tk-plain', '')
	cc := tk_open('mem://tk-cc', '100000000')
	for i in 1 .. 601 {
		d := '[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		tk_put(plain, d)
		tk_put(cc, d)
	}
	// the visit: the table is kept, standing — a later put goes to the tail
	assert tk_sql(cc, 'SELECT count(*) FROM orders') == tk_sql(plain, 'SELECT count(*) FROM orders')
	// the control: the seek-off list on the all-carry table, before any lacking put
	mut need := tk_control(cc, tk_statements)
	for sq in tk_bar_statements {
		need[sq] = true
	}
	for d in ['[orders id=9001]', '[orders id=9002 total=5]'] {
		tk_put(plain, d)
		tk_put(cc, d)
	}
	mut bad := tk_check(plain, cc, tk_statements, false, need, 'after a put lacking customer_id')
	bad << tk_check(plain, cc, tk_statements, true, need, 'after a put lacking customer_id')
	assert bad.len == 0, bad.join('\n')
	// an aggregate over a column some row lacks (9001 has no total) answers as the uncached store;
	// the aggregate kernels decline an absent cell (fused_agg.v), so no pass is asserted here
	for sq in ['SELECT count(*), sum(total) FROM orders', 'SELECT count(total) FROM orders'] {
		assert tk_sql(cc, sq) == tk_sql(plain, sq), sq
	}
	// the tail's chunks are keyed as the sealed ones: one key vector over the whole list
	ms := store_for_guard(cc) or { panic('no store') }
	mut ccache := unsafe { ms.col_cache }
	for _, src in ccache.srcs {
		l := src.list.shaped_record_list() or { continue }
		k0 := l.chunks[0].keys().map(it.key_value.string_value())
		for ch in l.chunks {
			assert ch.keys().map(it.key_value.string_value()) == k0, 'a chunk keyed ${ch.keys().map(it.key_value.string_value())} beside ${k0}'
		}
	}
}

// a put carrying an attribute the table has not had grows the table's key vector: the sealed
// chunks are put on it with the tail (ColFill.key_sealed, cx-platform-store#141, whose
// store_col_keyed_by_table_test.v asserts the fused pass) and the statements answer as the
// uncached store does
fn test_a_put_with_a_new_attribute_answers_as_the_uncached_store() {
	plain := tk_open('mem://tk-new-plain', '')
	cc := tk_open('mem://tk-new-cc', '100000000')
	for i in 1 .. 301 {
		d := '[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900}]'
		tk_put(plain, d)
		tk_put(cc, d)
	}
	tk_sql(cc, 'SELECT count(*) FROM orders')
	for d in ['[orders id=9001 note="x"]', '[orders id=9002]'] {
		tk_put(plain, d)
		tk_put(cc, d)
	}
	for sq in tk_statements {
		if sq.contains('paid') {
			continue
		}
		assert tk_sql(cc, sq) == tk_sql(plain, sq), sq
	}
}

fn tk_put_hash(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn tk_delete(h cx.Node, hash string) {
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hash)]) or {
		panic('delete: ${err}')
	}
	assert !is_err_value(r), 'delete: ${render_canonical(r)}'
}

// tk_rec_attr: record `r`'s value under `name`, none where the record lacks it
fn tk_rec_attr(r cx.Node, name string) ?cx.Node {
	if !r.is_map_node() {
		return none
	}
	for e in r.map_node().entries() {
		if e.key_type == .string_type && e.key_value.string_value() == name {
			return e.value
		}
	}
	return none
}

// tk_key_vectors: the distinct key vectors of the chunks of every kept list
fn tk_key_vectors(h cx.Node) []string {
	ms := store_for_guard(h) or { panic('no store') }
	mut ccache := unsafe { ms.col_cache }
	mut kvs := []string{}
	for _, src in ccache.srcs {
		l := src.list.shaped_record_list() or { continue }
		for ch in l.chunks {
			kv := ch.keys().map(it.key_value.string_value()).str()
			if kv !in kvs {
				kvs << kv
			}
		}
	}
	return kvs
}

// a delete in a sealed chunk rebuilds it without the deleted rows (ColFill.remove_rows). When the
// first row left lacks customer_id — a key that is not the chunk's last — a rebuild keyed by its
// rows' own keys cannot take the next full row (a fresh key before a known one) and splits the
// chunk onto a second key vector: every fused pass then declines the whole table, the cliff
// https://github.com/cx-home/cx-core-code/issues/334 measures by a put (design-core334c S2b)
fn test_a_delete_leaving_a_lacking_row_first_keeps_the_kept_list_on_the_column_engine() {
	plain := tk_open('mem://tk-del-plain', '')
	cc := tk_open('mem://tk-del-cc', '100000000')
	mut hash_of := map[i64]string{}
	for i in 1 .. 601 {
		d := if i % 10 == 4 {
			'[orders id=${i} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		} else {
			'[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		}
		tk_put(plain, d)
		hash_of[i] = tk_put_hash(cc, d)
	}
	// the visit: the table is kept, standing — a later delete rebuilds the chunk that held the row
	assert tk_sql(cc, 'SELECT count(*) FROM orders') == tk_sql(plain, 'SELECT count(*) FROM orders')
	ms := store_for_guard(cc) or { panic('no store') }
	mut ccache := unsafe { ms.col_cache }
	mut ch0 := &cx.Chunk(unsafe { nil })
	for _, src in ccache.srcs {
		l := src.list.shaped_record_list() or { continue }
		ch0 = l.chunks[0]
	}
	assert !isnil(ch0), 'no kept list after the visit'
	keys := ch0.keys().map(it.key_value.string_value())
	// the case needs customer_id before another key (a fresh LAST key fits any builder)
	assert 'customer_id' in keys && keys.last() != 'customer_id', 'the kept chunk is keyed ${keys}'
	// the first row of the chunk that lacks customer_id: every row before it is deleted, so it is
	// the first row left; one more full row after it goes too ("another row of that chunk")
	mut first_lacking := -1
	for r in 1 .. ch0.rows {
		if _ := tk_rec_attr(ch0.record(r), 'customer_id') {
			continue
		}
		first_lacking = r
		break
	}
	assert first_lacking > 0, 'no lacking row after the chunk first row'
	mut gone := []i64{}
	for r in 0 .. first_lacking {
		gone << (tk_rec_attr(ch0.record(r), 'id') or { panic('a row without id') }).int_value()
	}
	for r in first_lacking + 1 .. ch0.rows {
		if _ := tk_rec_attr(ch0.record(r), 'customer_id') {
			gone << (tk_rec_attr(ch0.record(r), 'id') or { panic('a row without id') }).int_value()
			break
		}
	}
	for id in gone {
		tk_delete(cc, hash_of[id])
		tk_delete(plain, hash_of[id])
	}
	// every fact is read before one assert, so a red run names each one ([s2b] lines)
	del_sqs := ['SELECT customer_id FROM orders ORDER BY customer_id LIMIT 200',
		'SELECT count(*) FROM orders WHERE customer_id IS NULL']
	why := 'after a delete left a row lacking customer_id first in its chunk'
	// both are bar statements: with the seek off each must take a fused pass
	mut del_need := map[string]bool{}
	for sq in del_sqs {
		del_need[sq] = true
	}
	mut bad := tk_check(plain, cc, del_sqs, false, del_need, why)
	bad << tk_check(plain, cc, del_sqs, true, del_need, why)
	kvs := tk_key_vectors(cc)
	println('[s2b] key vectors over the kept list: ${kvs.len} ${kvs}')
	if kvs.len != 1 {
		bad << 'the kept list carries ${kvs.len} key vectors: ${kvs}'
	}
	assert bad.len == 0, bad.join('\n')
}
