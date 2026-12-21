module store

// cx-platform-store#171 C2: after the warm-up count(*)'s column-cache visit of
// the #93 bar table (1.11 M documents), the serving process kept 61,842 live
// 64-hex strings in 5,923 partial 80 B spans (~46 MB of heap: ~10 live of 102
// slots a span) and 31,566 256 B pages: the visit read every document's page
// through StoreGraphGetter.get, and each read went into the page cache
// (store_page_cache_put, keyed by the page's hex name, reset at 65,536) — the
// visit's last 61,424 (1.11 M mod 65,536) stayed, their keys scattered among
// the visit's garbage. The visit reads each page once: like a text-index
// catch-up's fold, its reads do not fill the page cache, which keeps what
// point lookups read again. Red before the fix: the cache gains about one
// entry a document.
import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

const pc171_docs = 40_000
const pc171_batch = 2_000

fn pc171_put(h cx.Node, from int, n int) {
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

fn pc171_count(h cx.Node) []string {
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

// a read inside a nofill walk does not go into the page cache; outside it does
fn test_the_page_cache_takes_no_page_inside_a_nofill_walk_171() {
	mut ms := &MemStore{}
	store_page_cache_put(mut ms, 'aa', [u8(1)])
	assert ms.obj_cache.len == 1
	cold_nofill_enter()
	store_page_cache_put(mut ms, 'bb', [u8(2)])
	cold_nofill_exit()
	assert ms.obj_cache.len == 1, 'a nofill walk put a page'
	assert 'bb' !in ms.obj_cache
	store_page_cache_put(mut ms, 'cc', [u8(3)])
	assert ms.obj_cache.len == 2
}

fn test_a_col_cache_visit_leaves_the_page_cache_as_it_found_it_171() {
	$if windows {
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_pc171_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	assert !is_err_value(h), render_canonical(h)
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	ms.refs_floor = 4
	for b in 0 .. pc171_docs / pc171_batch {
		pc171_put(h, b * pc171_batch, pc171_batch)
	}
	for _ in 0 .. 8 {
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		if ms.obj_roots.len == 0 {
			break
		}
	}
	assert ms.cold != unsafe { nil }, 'the refs checkpoint made a cold tier'
	if e := store_col_cache_apply(h, '400000000') {
		panic('col-cache: ${render_canonical(e)}')
	}
	n0 := ms.obj_cache.len
	rows := pc171_count(h)
	n1 := ms.obj_cache.len
	println('pc171: count ${rows}; hot roots ${ms.obj_roots.len}; page cache entries before the visit ${n0}, after ${n1}')
	assert rows.len == 1 && rows[0].contains('${pc171_docs}'), 'count: ${rows}'
	assert n1 - n0 <= 64, 'the visit kept ${n1 - n0} pages in the page cache'
	// the walk's bracket is closed: the thread's next reads fill the cache again
	assert g_cold_tl_nofill == 0
}
