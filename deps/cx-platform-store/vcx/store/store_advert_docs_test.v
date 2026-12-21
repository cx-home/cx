module store

// store_advert_docs_test.v — cx-platform-store#55: a document put over the
// wire is a doc put (xsp_store_profile.md §5.3: `insert plane="docs"`), so
// the signed [store-advert] an attach sends does not grow with the documents
// remote clients write. A remote put-doc-text lands its objects and then
// sets the document's address to its root (refs-set, the E3 funnel
// store_ref_advance_local); that funnel recorded every such address as a
// named ref, so each remote write added one `[s plane="refs" …]` stream to
// the head set every later attach builds and signs. Measured on a daemon
// after reference#22's write rows (20,000 remote writes): 20,019 ref streams,
// a head set built by string concatenation under the store lock — 4.7-7 s
// of daemon CPU at every attach at 100,000 documents, every other session's
// verb waiting on that lock, the 1,000,000 run's write-4 hung (#55).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync

struct AdocLoopback {
	daemon cx.Node
}

fn (t &AdocLoopback) send(op string, query string, body string) (int, string, bool) {
	mut qp := map[string]string{}
	if query != '' {
		for part in query.split('&') {
			kv := part.split('=')
			if kv.len == 2 {
				qp[kv[0]] = kv[1]
			}
		}
	}
	resp := svc_profile_data_op(grpc_synth_req(op, '', body, qp, '', ''), t.daemon, op)
	mut status := 0
	if resp.is_element() {
		status = sw_attr(resp.element(), 'status').int()
	}
	return status, svc_response_body(resp), true
}

// a client handle whose object wire loops back to `daemon` in-process (the
// remote put path: objects-put, then refs-set of the document's address)
fn adoc_client(daemon cx.Node) cx.Node {
	rb, _, _ := store_remote_parse('cx-store+xsp://loopback:1/adoc/')
	mut ms := &MemStore{
		url:         'cx-store+xsp://loopback:1/adoc/'
		backend:     'cx-store'
		encoding:    'cxbin'
		compression: 'none'
		is_open:     true
		op_lock:     sync.new_mutex()
		remote:      rb
		obj_backend: cxstore.ObjectBackend(&RemoteObjectBackend{
			transport: ObjWireTransport(&AdocLoopback{
				daemon: daemon
			})
		})
	}
	id := store_register(ms)
	return store_handle_element(id, ms)
}

fn adoc_write(client cx.Node, from int, to int) {
	for i in from .. to {
		r := store_stdlib_builtin_inner('store-put-doc-text', [client,
			store_str("[doc id=w${i} [status open] [title 'amber basin cedar delta ${i}']]")]) or {
			panic('put-doc-text')
		}
		assert !is_err_value(r), 'remote put-doc-text ${i}: ${render_canonical(r)}'
	}
}

fn adoc_head_set(daemon cx.Node) string {
	return sx_advert_head_set(daemon, true) or { panic('head set') }
}

fn test_a_remote_doc_put_is_a_doc_put_and_the_advert_does_not_grow() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_adoc_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}'
	daemon := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open') }
	assert !is_err_value(daemon), 'open refused'
	client := adoc_client(daemon)
	adoc_write(client, 0, 20)
	hs20 := adoc_head_set(daemon)
	adoc_write(client, 20, 400)
	hs400 := adoc_head_set(daemon)
	assert hs400.count('plane="refs"') == 0, 'a remote doc put names no ref stream: ${hs400#[..300]}'
	assert hs400.count('[s ') == hs20.count('[s '), 'the head set names the same streams at 20 and 400 remote writes: ${hs20.count('[s ')} -> ${hs400.count('[s ')}'
	assert hs400.len - hs20.len <= 4, 'the head set does not grow with remote writes: ${hs20.len} -> ${hs400.len} bytes'
	// the 400 writes are on the docs plane, one insert each, as a local put's
	assert hs400.contains('[s plane="docs" pos=400]'), 'the docs plane holds the 400 remote puts: ${hs400}'
	// a second put of the same document is no new act (a local put's dedup)
	adoc_write(client, 0, 1)
	assert adoc_head_set(daemon).contains('[s plane="docs" pos=400]'), 'a re-put of a stored document is no act'
	// the lineage survives a reopen: the same epoch, the same head set
	boot := hs400.all_after('boot="').all_before('"')
	store_stdlib_builtin('store-close', [daemon]) or {}
	again := store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('reopen') }
	hsr := adoc_head_set(again)
	store_stdlib_builtin('store-close', [again]) or {}
	assert hsr.all_after('boot="').all_before('"') == boot, 'the reopen keeps the epoch (no reseed): ${hsr}'
	assert hsr.contains('[s plane="docs" pos=401]') || hsr.contains('[s plane="docs" pos=400]'), 'the reopen resumes the docs plane: ${hsr}'
}
