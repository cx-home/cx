module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_col_keyed_by_table_test.v — https://github.com/cx-home/cx-platform-store/issues/141: the
// column engine reads a kept list only when every chunk carries ONE key vector (fj_keys,
// cx-core-code fused_join.v). A chunk the visit's builder seals is keyed by its FIRST record: the
// builder starts a fresh chunk every cx.chunk_rows_max rows, and a chunk whose first row lacks a
// mid-vector column is keyed without it, the next full row does not fit and the chunk splits
// (road 3); a row or a put carrying an attribute the table has not had grows the vector after
// chunks are sealed narrower (road 4). Either way every fused pass declined the whole table and
// each statement walked it. The table's chunks are keyed by the table (ColFill.key_sealed), a
// key a chunk lacks read absent.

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

fn kt_open(url string, bytes string) cx.Node {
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

fn kt_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

fn kt_sql(h cx.Node, sq string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(sq)], mut env) or {
		panic('sql: ${err}')
	}
	assert !is_err_value(r), '${sq}: ${render_canonical(r)}'
	return render_canonical(r)
}

// kt_check: each statement answers on the col-cache store `cc` as on the uncached store `plain`,
// and — with the kept-list seek off (g_store_colseek_off, restored after) — a fused pass took it.
// Every fact is printed before the caller's one assert ([k141] lines).
fn kt_check(plain cx.Node, cc cx.Node, sqs []string, why string) []string {
	was := g_store_colseek_off
	g_store_colseek_off = true
	defer {
		g_store_colseek_off = was
	}
	mut bad := []string{}
	for sq in sqs {
		want := kt_sql(plain, sq)
		r0 := g_fused_runs
		t0 := g_fused_topn_runs
		got := kt_sql(cc, sq)
		fused := g_fused_runs > r0 || g_fused_topn_runs > t0
		println('[k141] ${sq}: equal ${got == want} fused ${fused}')
		if got != want {
			bad << '${sq}\n  col-cache: ${got.limit(300)}\n  uncached:  ${want.limit(300)}'
		}
		if !fused {
			bad << '${sq}: ${why}, no fused pass took the kept list'
		}
	}
	return bad
}

// kt_lists: the shaped record lists the col-cache keeps on `h`
fn kt_lists(h cx.Node) []&cx.ShapedRecordList {
	ms := store_for_guard(h) or { panic('no store') }
	mut ccache := unsafe { ms.col_cache }
	mut out := []&cx.ShapedRecordList{}
	for _, src in ccache.srcs {
		l := src.list.shaped_record_list() or { continue }
		out << l
	}
	return out
}

// kt_key_vectors: the distinct key vectors of the chunks of every kept list
fn kt_key_vectors(h cx.Node) []string {
	mut kvs := []string{}
	for l in kt_lists(h) {
		for ch in l.chunks {
			kv := ch.keys().map(it.key_value.string_value()).str()
			if kv !in kvs {
				kvs << kv
			}
		}
	}
	return kvs
}

// kt_lacks: record `r` has no key `name`
fn kt_lacks(r cx.Node, name string) bool {
	if !r.is_map_node() {
		return false
	}
	for e in r.map_node().entries() {
		if e.key_type == .string_type && e.key_value.string_value() == name {
			return false
		}
	}
	return true
}

const kt_order = 'SELECT customer_id FROM orders ORDER BY customer_id LIMIT 200'

// road 3 (the visit): a kept table of more than one chunk where the first row of the second chunk
// lacks customer_id, a mid-vector column ([_ id customer_id total paid]); a row late in the second
// chunk carries an attribute (note) the first chunk never had (road 4 on the visit)
fn test_road3_a_chunk_whose_first_row_lacks_a_column_keeps_one_key_vector() {
	plain := kt_open('mem://kt3-plain', '')
	cc := kt_open('mem://kt3-cc', '1000000000')
	n := cx.chunk_rows_max + 3000
	for i in 0 .. n {
		d := if i == cx.chunk_rows_max || i == cx.chunk_rows_max + 1 {
			'[orders id=${i} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		} else if i == n - 10 {
			'[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0} note="late"]'
		} else {
			'[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		}
		kt_put(plain, d)
		kt_put(cc, d)
	}
	// the visit
	assert kt_sql(cc, 'SELECT count(*) FROM orders') == kt_sql(plain, 'SELECT count(*) FROM orders')
	mut bad := []string{}
	ls := kt_lists(cc)
	println('[k141] road 3: kept lists ${ls.len}')
	if ls.len != 1 {
		bad << 'the col-cache keeps ${ls.len} lists, not one'
	} else {
		l := ls[0]
		lacks := l.chunks.len > 1 && kt_lacks(l.chunks[1].record(0), 'customer_id')
		println('[k141] road 3: chunks ${l.chunks.len} rows ${l.len()} chunk1 first row lacks customer_id ${lacks}')
		if l.chunks.len < 2 {
			bad << 'the kept list is ${l.chunks.len} chunk(s), not more than one'
		} else if !kt_lacks(l.chunks[1].record(0), 'customer_id') {
			bad << 'the second chunk first row carries customer_id: the case is not set'
		}
	}
	kvs := kt_key_vectors(cc)
	println('[k141] road 3: key vectors over the kept list: ${kvs.len} ${kvs}')
	if kvs.len != 1 {
		bad << 'after the visit the kept list carries ${kvs.len} key vectors: ${kvs}'
	}
	bad << kt_check(plain, cc, [kt_order, 'SELECT count(*) FROM orders',
		'SELECT count(*) FROM orders WHERE customer_id IS NULL'], 'after the visit (road 3)')
	assert bad.len == 0, bad.join('\n')
}

// road 4 (a put): after the visit, a put carrying an attribute the table has not had; the list
// still carries one key vector (the sealed chunks read note absent) and the column engine answers
fn test_road4_a_put_with_a_new_attribute_keeps_one_key_vector() {
	plain := kt_open('mem://kt4-plain', '')
	cc := kt_open('mem://kt4-cc', '100000000')
	for i in 1 .. 601 {
		d := '[orders id=${i} customer_id=${(i * 7) % 20 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]'
		kt_put(plain, d)
		kt_put(cc, d)
	}
	// the visit: the table is kept, standing — a later put goes to the tail
	assert kt_sql(cc, 'SELECT count(*) FROM orders') == kt_sql(plain, 'SELECT count(*) FROM orders')
	for d in ['[orders id=9001 customer_id=4 total=5 paid=true note="x"]', '[orders id=9002 total=7]'] {
		kt_put(plain, d)
		kt_put(cc, d)
	}
	mut bad := kt_check(plain, cc, ['SELECT count(*) FROM orders', kt_order], 'after a put with a new attribute (road 4)')
	kvs := kt_key_vectors(cc)
	println('[k141] road 4: key vectors over the kept list: ${kvs.len} ${kvs}')
	if kvs.len != 1 {
		bad << 'after a put with a new attribute the kept list carries ${kvs.len} key vectors: ${kvs}'
	}
	// the new column answers too (the sealed rows read it absent)
	for sq in ['SELECT count(*) FROM orders WHERE note IS NULL', 'SELECT id FROM orders WHERE note = \'x\''] {
		if kt_sql(cc, sq) != kt_sql(plain, sq) {
			bad << '${sq}: the col-cache answers unlike the uncached store'
		}
	}
	assert bad.len == 0, bad.join('\n')
}
