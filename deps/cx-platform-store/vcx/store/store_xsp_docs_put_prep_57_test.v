module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import sync

// store_xsp_docs_put_prep_57_test.v — cx-platform-store#57 (bulk load vs PostgreSQL JSONB): the
// put-docs verb prepares a large batch's documents (canonical text, address, tree) on workers
// before it stages them (store_put_docs_preps, #26), but the daemon's docs-put ran the batch with
// no prepared documents, so the thread serving it prepared every one itself: 641 of that thread's
// 13,441 samples through the 1,000,000-document load (box-p-swg3w, store 691c668). A docs-put of
// store_put_docs_prep_par_min documents or more now hands the run its documents prepared on the
// workers; the mount holds what the same batch put on a local store holds, and a refused batch is
// refused as before.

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

fn dpp_doc(i int) string {
	return match i % 7 {
		3 { '[doc id=p${i} [title \'no status ${i}\'] [n ${i}] [ok true]]' }
		5 { '[doc \'one string ${i}\']' }
		else { '[doc id=p${i} lat=${i % 80}.500 lon=-${i % 170}.250 [status open] [title \'amber basin cedar ${i}\'] [body \'ember fjord grove heath inlet\']]' }
	}
}

fn dpp_open(name string) cx.Node {
	caps_set_all()
	h := store_open_impl('mem://${name}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	return h
}

// the daemon's docs-put, served as sx_dispatch_locked serves it (the mount's op-lock held across
// the verb): each document crosses as framed ast_bin; answers the reply text
fn dpp_docs_put(h cx.Node, mut ms MemStore, texts []string, base int) string {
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
	mut sb := []string{cap: texts.len + 2}
	sb << '[docs-put'
	for i, t in texts {
		d := cx.parse(t) or { panic('parse ${t}: ${err}') }.elements[0]
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		sb << ' [d alias=\'orders/${base + i}\' [body::bytes 0x${bin.hex()}]]'
	}
	sb << ']'
	req := cx.parse(sb.join('')) or { panic('request') }.elements[0].element()
	store_lock_enter(mut ms)
	srv.mu.lock()
	sx_docs_put_locked(mut srv, mut c, 3, req, h)
	srv.mu.unlock()
	store_lock_exit(mut ms)
	// a batch of sx_bulk_release_docs or more holds its answer for the reader
	if c.release_reply.len > 0 {
		return c.release_reply.bytestr()
	}
	mut b := []u8{}
	if sx_out_try_pop(c, mut b) {
		return b.bytestr()
	}
	return ''
}

// the same documents by the put-docs verb on a local store
fn dpp_local_put(h cx.Node, texts []string, base int) []string {
	mut docs := []cx.Node{cap: texts.len}
	mut names := []cx.Node{cap: texts.len}
	for i, t in texts {
		d := cx.parse(t) or { panic('parse ${t}: ${err}') }
		docs << d.elements[0]
		names << store_str('orders/${base + i}')
	}
	r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs), cx.mk_map([
		cx.mk_entry('aliases', store_seq(names)),
	])]) or { panic('put-docs: ${err}') }
	assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
	mut out := []string{}
	for it in r.element().items {
		out << sw_scalar(it)
	}
	return out
}

fn dpp_alias(h cx.Node, name string) string {
	r := store_stdlib_builtin_inner('store-get-alias', [h, store_str(name)]) or { panic('get-alias: ${err}') }
	return render_canonical(r)
}

fn test_a_large_docs_put_is_prepared_on_the_workers_and_holds_the_same_store() {
	n := store_put_docs_prep_par_min * 2 + 311
	mut texts := []string{cap: n}
	for i in 0 .. n {
		texts << dpp_doc(i)
	}
	// one document twice in the batch: one address, two aliases
	texts[n - 1] = texts[7]
	ha := dpp_open('dpp-daemon')
	hb := dpp_open('dpp-local')
	mut a := store_for_guard(ha) or { panic('no store') }
	mut b := store_for_guard(hb) or { panic('no store') }
	p0 := sx_docs_put_preps
	reply := dpp_docs_put(ha, mut a, texts, 0)
	assert reply.contains('docs-put-result'), 'docs-put: ${reply#[..200]}'
	assert sx_docs_put_preps - p0 == 1, 'a ${n}-document docs-put was prepared on the workers ${sx_docs_put_preps - p0} times'
	hashes := dpp_local_put(hb, texts, 0)
	assert hashes.len == n
	// every address the local put answered is in the daemon's reply, in order
	mut at := 0
	for i, hx in hashes {
		k := reply.index_after(hx, at) or { -1 }
		assert k >= 0, 'document ${i}: the reply does not carry ${hx} after position ${at}'
		at = k
	}
	assert store_root_count(a) == store_root_count(b), 'the mount holds ${store_root_count(a)} documents, the local store ${store_root_count(b)}'
	assert store_root_count(a) == n - 1
	assert store_root_keys(a) == store_root_keys(b), 'the documents order differs'
	for i in [0, 3, 5, 7, 1024, n - 2, n - 1] {
		assert dpp_alias(ha, 'orders/${i}') == dpp_alias(hb, 'orders/${i}'), 'alias orders/${i}'
		assert dpp_alias(ha, 'orders/${i}').contains(hashes[i]), 'alias orders/${i} names ${dpp_alias(ha,
			'orders/${i}')}, not ${hashes[i]}'
	}
	for i in [0, 3, 5, n - 2] {
		da := store_stdlib_builtin_inner('store-get-doc', [ha, store_str(hashes[i])]) or { panic('get-doc') }
		db := store_stdlib_builtin_inner('store-get-doc', [hb, store_str(hashes[i])]) or { panic('get-doc') }
		assert render_canonical(da) == render_canonical(db), 'document ${i} reads back differently'
	}
}

fn test_a_small_docs_put_is_prepared_by_the_run_as_before() {
	h := dpp_open('dpp-small')
	mut ms := store_for_guard(h) or { panic('no store') }
	mut texts := []string{}
	for i in 0 .. 40 {
		texts << dpp_doc(i)
	}
	p0 := sx_docs_put_preps
	reply := dpp_docs_put(h, mut ms, texts, 0)
	assert reply.contains('docs-put-result'), 'docs-put: ${reply#[..200]}'
	assert sx_docs_put_preps == p0, 'a 40-document docs-put went to the prep workers'
	assert store_root_count(ms) == 40
}

// a second large batch of documents the mount already holds stages nothing and answers their
// addresses (the run reads each prepared address against the store, as it did its own)
fn test_a_large_docs_put_of_held_documents_adds_none() {
	n := store_put_docs_prep_par_min + 5
	mut texts := []string{cap: n}
	for i in 0 .. n {
		texts << dpp_doc(i)
	}
	h := dpp_open('dpp-again')
	mut ms := store_for_guard(h) or { panic('no store') }
	r1 := dpp_docs_put(h, mut ms, texts, 0)
	assert r1.contains('docs-put-result')
	held := store_root_count(ms)
	r2 := dpp_docs_put(h, mut ms, texts, 0)
	assert r2.contains('docs-put-result'), 'docs-put again: ${r2#[..200]}'
	assert store_root_count(ms) == held, 'a re-put added ${store_root_count(ms) - held} documents'
}
