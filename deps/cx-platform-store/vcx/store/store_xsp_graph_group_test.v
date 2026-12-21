module store

import code {
	caps_set_all,
	render_canonical,
}
import crypto.sha256
import cx
import os
import time

// cx-platform-store#17, #18 T-2 (xsp_store_profile.md "Writes off the server
// lock"; store.md §10.1 group commit): an object-graph write on the XSP store
// profile (objects-put, refs-set) commits through the store's group commit.
// Its objects and ref advances are validated and staged under the store's
// lock, the lock is released before the device flush, and the answer waits
// for the flush that covers the write. Writes from parallel sessions share a
// flush, and every object and ref is on disk after a reopen.

fn xgg_mh(b []u8) string {
	d := sha256.sum256(b)
	return '1220${d.hex()}'
}

fn xgg_req(text string) cx.Element {
	return *(cx.parse(text) or { panic(err) }).elements[0].element()
}

fn xgg_put(payload string) cx.Element {
	b := payload.bytes()
	return xgg_req('[objects-put [o h::bytes=0x${xgg_mh(b)} [bytes::bytes 0x${b.hex()}]]]')
}

fn xgg_set(key string, payload string) cx.Element {
	return xgg_req('[refs-set [r key="${key}" root::bytes=0x${xgg_mh(payload.bytes())}]]')
}

fn xgg_open(root string) (cx.Node, &MemStore) {
	local := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('open')
	}
	ms := store_for_guard(local) or { panic('store') }
	return local, ms
}

fn xgg_writer(mut ms MemStore, w int, per int) []string {
	mut fails := []string{}
	for i in 0 .. per {
		p := 'w${w}-o${i}'
		a := sx_graph_group(mut ms, xgg_put(p))
		if !a.ok {
			fails << 'objects-put ${p}: ${render_canonical(a.err)}'
		}
		b := sx_graph_group(mut ms, xgg_set('k-${p}', p))
		if !b.ok {
			fails << 'refs-set k-${p}: ${render_canonical(b.err)}'
		}
	}
	return fails
}

fn xgg_lead_wait(mut ms MemStore, ticket u64, done chan string) {
	store_gc_wait(mut ms, ticket) or {
		done <- err.msg()
		return
	}
	done <- 'ok'
}

fn xgg_write(mut ms MemStore, req cx.Element, done chan SxWriteOut) {
	done <- sx_graph_group(mut ms, req)
}

fn test_a_graph_write_is_staged_under_the_lock_and_answered_after_the_flush_that_covers_it() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_xsp_graph_group_a_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	local, mut ms := xgg_open(root)
	assert ms.backend == 'cxpack' && ms.op_lock != unsafe { nil }
	// another writer's flush is in flight: a graph write stages, lets the
	// store's lock go, and waits for a flush that covers it
	store_gc_init(mut ms)
	mut g := ms.gc_state
	g.mu.@lock()
	g.flushing = true
	g.mu.unlock()
	done := chan SxWriteOut{cap: 1}
	writer := spawn xgg_write(mut ms, xgg_put('staged-object'), done)
	mut staged := false
	for _ in 0 .. 500 {
		g.mu.@lock()
		s := ms.gc_staged
		g.mu.unlock()
		if s == 1 {
			staged = true
			break
		}
		time.sleep(2 * time.millisecond)
	}
	assert staged, 'the objects-put did not stage under the store lock'
	// staged and unanswered: the store's lock is free while it waits
	assert store_try_enter(mut ms), 'the store lock was held while the write waited for its flush'
	store_lock_exit(mut ms)
	mut answered := false
	select {
		_ := <-done {
			answered = true
		}
		100 * time.millisecond {}
	}
	assert !answered, 'the write answered before a flush covered it'
	// the in-flight flush ends without covering it: the write leads its own
	store_gc_release_write(mut g)
	out := <-done
	writer.wait()
	assert out.ok && out.reply.contains('stored=1'), out.reply
	assert ms.gc_state.durable >= 1 && ms.gc_state.flushes >= 1, 'no group flush covered the write'
	assert ms.lock_depth == 0
	// a refused write (an address that does not match its bytes) stages nothing
	bad := xgg_req('[objects-put [o h::bytes=0x${xgg_mh('other'.bytes())} [bytes::bytes 0x${'mismatch'.bytes().hex()}]]]')
	r := sx_graph_group(mut ms, bad)
	assert !r.ok && render_canonical(r.err).contains('CXER5017'), render_canonical(r.err)
	store_stdlib_builtin_inner('store-close', [local]) or { cx.mk_string('') }
}

fn test_graph_writes_from_parallel_sessions_share_a_flush_and_land_on_disk() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_xsp_graph_group_b_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	local, mut ms := xgg_open(root)
	nw := 8
	per := 6
	mut ths := []thread []string{}
	for w in 0 .. nw {
		ths << spawn xgg_writer(mut ms, w, per)
	}
	mut fails := []string{}
	for t in ths {
		fails << t.wait()
	}
	assert fails.len == 0, fails.join('; ')
	n := u64(2 * nw * per)
	assert ms.gc_staged == n, '${ms.gc_staged} writes staged through the group commit, want ${n}'
	assert ms.gc_state.durable == ms.gc_staged
	fl := store_group_commit_flushes(ms)
	assert fl > 0 && fl < n, '${fl} flushes for ${n} graph writes: they did not share a flush'
	assert ms.lock_depth == 0
	store_stdlib_builtin_inner('store-close', [local]) or { cx.mk_string('') }
	// every object and every ref after a reopen
	local2, ms2 := xgg_open(root)
	getter := store_graph_getter(ms2)
	for w in 0 .. nw {
		for i in 0 .. per {
			p := 'w${w}-o${i}'
			d := sha256.sum256(p.bytes())
			got := getter.get(d[..]) or { []u8{} }
			assert got.bytestr() == p, 'object ${p} after a reopen: ${got.bytestr()}'
			rt := store_root(ms2, 'k-${p}') or { []u8{} }
			assert rt.hex() == d[..].hex(), 'ref k-${p} after a reopen: ${rt.hex()}'
		}
	}
	store_stdlib_builtin_inner('store-close', [local2]) or { cx.mk_string('') }
}
