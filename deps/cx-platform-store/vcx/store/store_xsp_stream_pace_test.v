module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import sync

// store_xsp_stream_pace_test.v — xsp_store_profile.md §4.1 stream mechanics
// (cx-platform-store#53): a result stream with no declared window sends every
// result, paced by the connection's outbound queue — it stops pushing when
// the queue is full and resumes as the connection's writer drains it; no
// stream closes its connection for its own size. A query over the store wire
// answering more results than the queue holds (1,024 frames) closed the
// connection ('outbound queue wedged') and the client's query refused
// CXER1101 'connection closed mid-stream' (cx-platform-reference#22's path
// row at 10,000 documents: 3,333 matches).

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

fn pace_server(h cx.Node) (&StoreXspServer, int) {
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
	id := srv.next_conn
	srv.conns[id] = &SxConn{
		id:          id
		out:         chan &SxOutFrame{cap: 1024}
		open:        true
		established: true
		mount:       'main'
	}
	return srv, id
}

fn test_an_unwindowed_query_answering_more_than_the_outbound_queue_holds_sends_every_result() {
	caps_set_all()
	h := store_open_impl('mem://sx-pace', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	for i in 0 .. 2500 {
		st := if i % 2 == 0 { 'held' } else { 'open' }
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=d${i} [status ${st}]]')]) or {
			panic('put: ${err}')
		}
		assert !is_err_value(r), render_canonical(r)
	}
	mut srv, id := pace_server(h)
	mut c := srv.conns[id] or { panic('no connection') }
	doc := cx.parse('[query path="//doc"]') or { panic('parse: ${err}') }
	req := doc.elements[0].element()
	srv.mu.lock()
	sx_stream_start_locked(mut srv, mut c, 3, req, h)
	srv.mu.unlock()
	assert c.open, 'the stream closed its connection'
	// the connection's writer drains the queue, a frame at a time
	mut results := 0
	mut eos := ''
	for _ in 0 .. 10_000 {
		mut b := []u8{}
		if !sx_out_try_pop(c, mut b) {
			break
		}
		t := b.bytestr()
		if t.contains('[eos count=') {
			eos = t[t.index('[eos count=') or { 0 }..].all_before(']') + ']'
		} else if t.contains('[result ') {
			results++
		}
		sx_conn_wrote(mut srv, mut c)
	}
	assert c.open, 'the connection closed after ${results} results'
	assert results == 2500, '${results} results of 2,500'
	assert eos == '[eos count=2500]', 'the stream ended `${eos}`'
	assert id !in srv.conns || 3 !in c.streams, 'the stream state outlived its eos'
	// a reply still finds room while a stream is paced: the queue keeps it
	srv.mu.lock()
	sx_stream_start_locked(mut srv, mut c, 5, req, h)
	assert c.open && c.out.len < c.out.cap, 'a paced stream filled the whole queue'
	sx_reply_locked(mut srv, c.id, 7, '[pong]')
	srv.mu.unlock()
	assert c.open, 'a reply beside a paced stream closed the connection'
}
