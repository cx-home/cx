module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import sync

// store.md §10.1 Resident memory, §6.9 (cx-platform-store#58): a docs-put folds its documents into
// the mount's stored text index before the batch's collection and before its answer. The daemon's
// dispatch holds the mount's op-lock across the verb (sx_dispatch_locked's guard), and the index
// follows a write at the lock's outermost exit (store_lock_exit) — after the docs-put had run its
// explicit collection and queued its answer. The fold of the last batch then ran after the client
// had its answer, and its garbage stayed pooled and resident: on cx-platform-reference#22's
// 100,000-document load the daemon read 339 MB at the load's end and 183 MB a second later, the
// last batch's fold (ft_index_add over 10,000 documents) running between the two.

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

fn test_a_docs_put_folds_the_text_index_before_it_answers() {
	caps_set_all()
	h := store_open_impl('mem://bulk-ft-fold', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	store_ft_index_apply(h, 'true')
	mut ms := store_for_guard(h) or { panic('no store') }
	assert ms.ft_ix != unsafe { nil }, 'ft-index=true builds the index over the empty store'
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
		d := cx.parse('[doc id=d${i} [title \'amber basin cedar ${i}\']]') or { panic('parse') }.elements[0]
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
	f := unsafe { ms.ft_ix }
	folded := f.folded
	store_lock_exit(mut ms)
	mut b := []u8{}
	assert sx_out_try_pop(c, mut b), 'the docs-put answered'
	assert b.bytestr().contains('docs-put-result'), 'the answer is the batch result: ${b.bytestr()#[..200]}'
	assert folded == n, 'the docs-put answered with ${folded} of its ${n} documents in the text index (the fold ran after the answer)'
	assert f.folded == n
}

// a bulk docs-put's answer waits for its reader's release (store.md §10.1): the collection that
// returns the batch's pages runs once the reader's turn on the frame has returned, since inside the
// verb the frame — the request and every document in it — is still the reader's (cell
// collector-epic-124: 174 MB live after reference#22's last batch, 117 MB once the connection closed)
fn test_a_bulk_docs_puts_answer_waits_for_its_readers_release() {
	caps_set_all()
	h := store_open_impl('mem://bulk-release-held', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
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
	mut sb := '[docs-put'
	for i in 0 .. sx_bulk_release_docs {
		d := cx.parse('[doc id=b${i}]') or { panic('parse') }.elements[0]
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		sb += ' [d [body::bytes 0x${bin.hex()}]]'
	}
	req := cx.parse(sb + ']') or { panic('request') }.elements[0].element()
	srv.mu.lock()
	sx_docs_put_locked(mut srv, mut c, 5, req, h)
	srv.mu.unlock()
	mut b := []u8{}
	assert !sx_out_try_pop(c, mut b), 'a bulk docs-put answered inside the verb, before its collection could free the frame'
	assert c.release_n == sx_bulk_release_docs
	sx_reader_release(mut srv, mut c)
	assert c.release_n == 0
	assert sx_out_try_pop(c, mut b), 'the release sends the held answer'
	assert b.bytestr().contains('docs-put-result'), 'the held answer is the batch result'
	// a small docs-put answers inside the verb, with no collection of its own
	small := cx.parse('[docs-put [d [body::bytes 0x${cx.emit_ast_bin(cx.Document{
		elements: [cx.parse('[doc id=s]') or { panic('p') }.elements[0]]
	}).hex()}]]]') or { panic('small') }.elements[0].element()
	srv.mu.lock()
	sx_docs_put_locked(mut srv, mut c, 7, small, h)
	srv.mu.unlock()
	assert c.release_n == 0
	assert sx_out_try_pop(c, mut b), 'a small docs-put answers at once'
}
