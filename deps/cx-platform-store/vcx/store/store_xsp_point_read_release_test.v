module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os
import sync
import sync.stdatomic

// store.md §10.1 Resident memory (cx-platform-store#61, #60): a connection that read in bulk renews
// the stores' mapped files at its close (cx-platform-store#88), but only a streamed read counted
// toward it. reference#22's read row — 10,000 point reads by key, one `get` each — counted nothing,
// so the pack pages its reads faulted in stayed resident: on box-p (store 63f8b9f) 315 MB of the
// held packs (store-*.cxpack) and 127 MB of the refs levels after the row, an RSS of 736 MB over a
// 284 MB footprint, and still 379 MB of mapped files after write-4. A point read counts one entry, a
// query-count the rows it counted; and the release runs as the reader closes, before it waits for
// the connection's writer to leave, so the resident set is back by the time the peer has gone.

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

fn pr_serve(mut srv StoreXspServer, mut c SxConn, text string) string {
	req := cx.parse(text) or { panic('request ${text}') }.elements[0].element()
	srv.mu.lock()
	sx_dispatch_verb_locked(mut srv, mut c, 3, req)
	srv.mu.unlock()
	mut b := []u8{}
	assert sx_out_try_pop(c, mut b), '${text} answered'
	return b.bytestr()
}

fn test_point_reads_and_counts_are_read_entries() {
	caps_set_all()
	h := store_open_impl('mem://point-read-release', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	mut hashes := []string{}
	for k in 0 .. 3 {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[doc id=p${k} [status open]]')]) or {
			panic(err)
		}
		assert !is_err_value(r), render_canonical(r)
		hashes << sw_scalar(r)
	}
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
	for hs in hashes {
		a := pr_serve(mut srv, mut c, '[get hash="${hs}"]')
		assert a.contains('present=true'), a#[..200]
	}
	assert c.read_entries == 3, 'three point reads counted ${c.read_entries} entries'
	a := pr_serve(mut srv, mut c, '[query-count path="//doc"]')
	assert a.contains('rows=3'), a#[..200]
	assert c.read_entries == 6, 'a query-count of 3 rows counted ${c.read_entries - 3} entries'
	// a point reader of sx_bulk_release_docs documents releases at its close
	mut d := &SxConn{
		id:   9
		open: true
	}
	for _ in 0 .. sx_bulk_release_docs {
		sx_conn_read_mark(mut d, 1)
	}
	assert d.read_entries >= sx_bulk_release_docs
}

fn test_the_reader_releases_before_it_waits_for_the_writer() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'store_xsp_serve.v')) or {
		assert false, 'read store_xsp_serve.v: ${err}'
		return
	}
	i := src.index('fn sx_conn_reader(') or { -1 }
	assert i >= 0
	body := src[i..]
	end := body.index('\n}\n') or { body.len }
	r := body[..end]
	rel := r.index('sx_conn_closed_release(c)') or { -1 }
	leave := r.index('sx_conn_leave(c)') or { -1 }
	assert rel >= 0 && leave > rel, 'sx_conn_reader releases only after it leaves its handle to the writer'
}

// cx-platform-store#59 (write-1 memory): a docs-put of sx_bulk_release_docs documents marks its
// connection a bulk writer, which collects at its close (cx-platform-store#58); reference#22's
// write-1 is 10,000 one-document puts on one connection and marked nothing, so the collector's
// pool after the row stayed at the writes' high water. Single writes add up as streamed reads do.
fn test_single_writes_add_up_to_a_bulk_writer() {
	mut c := &SxConn{
		id:   11
		open: true
	}
	for _ in 0 .. sx_bulk_release_docs - 1 {
		sx_conn_bulk_mark(mut c, 1)
	}
	assert stdatomic.load_u64(&c.bulk) == 0, 'below sx_bulk_release_docs documents: no release'
	sx_conn_bulk_mark(mut c, 1)
	assert stdatomic.load_u64(&c.bulk) == 1, '${sx_bulk_release_docs} one-document puts did not mark a bulk writer'
}
