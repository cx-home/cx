module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import sync

// store.md §6.5 (cx-platform-store#62, #65): a docs-put folds its documents into the mount's declared
// range indexes inside the verb, as the stored text index follows it (§6.9). A range index folded only
// at a seek: the first path or geo query after a bulk load folded every document loaded since, one query
// holding the store for the whole fold — on cx-platform-reference#22's 1,000,000 documents that one
// query per run was the path and geo rows' whole rate and p99 gap (cell store-seat-126: path p50 0.8 ms
// at 0.9 queries/s; geo p50 0.4 ms at 0.4 queries/s, p99 10,013 ms).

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

fn test_a_docs_put_folds_the_declared_range_indexes_before_it_answers() {
	caps_set_all()
	h := store_open_impl('mem://bulk-range-fold', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/@lat //doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	mut ms := store_for_guard(h) or { panic('no store') }
	assert ms.range_ix != unsafe { nil } && ms.range_ix.ixs.len == 2
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{}
		ctx: ServeContext{
			mounts: {
				'main': h
			}
		}
	}
	srv.next_conn++
	mut c := &SxConn{
		id:          srv.next_conn
		out:         sx_out_queue()
		open:        true
		established: true
		mount:       'main'
	}
	srv.conns[c.id] = c
	n := 64
	mut sb := '[docs-put'
	for i in 0 .. n {
		d := cx.parse('[doc id=d${i} lat=${i % 30}.5 [status ${if i % 3 == 0 { 'held' } else { 'open' }}]]') or {
			panic('parse')
		}.elements[0]
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		sb += ' [d [body::bytes 0x${bin.hex()}]]'
	}
	req := cx.parse(sb + ']') or { panic('request') }.elements[0].element()
	// as sx_dispatch_locked serves it: the mount's op-lock held across the verb, under the server's
	store_lock_enter(mut ms)
	srv.mu.lock()
	sx_docs_put_locked(mut srv, mut c, 3, req, h)
	srv.mu.unlock()
	set := unsafe { ms.range_ix }
	folded := set.ixs.map(it.built_len)
	store_lock_exit(mut ms)
	mut b := []u8{}
	assert sx_out_try_pop(c, mut b), 'the docs-put answered'
	assert b.bytestr().contains('docs-put-result'), 'the answer is the batch result: ${b.bytestr()#[..200]}'
	assert folded == [n, n], 'the docs-put answered with ${folded} of its ${n} documents in the range indexes (the fold waits for the first query)'
	// and a query answers from the folded index as before: 22 of the 64 have status held
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string('//doc[= $_/status "held"]')]) or {
		panic('query-count: ${err}')
	}
	assert !is_err_value(r), render_canonical(r)
	assert render_canonical(r) == '22', 'query-count answered ${render_canonical(r)}'
}
