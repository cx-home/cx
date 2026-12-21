module fabric

import cx
import store
import identity { session_kv }
import xsp { xsp_auth_stdlib_builtin }
import code { NetHandle, bytes_node, crypto_random_octets, crypto_string_node, is_err_value, render_canonical, x25519_clamp, x25519_scalar_base_mult }
import encoding.hex
import sync

// cx-platform-store#160 / cx-platform-fabric#22: a served attach keeps nothing
// once its connection is gone. The prove turn ran the session layer's
// attach-xsp, which ESTABLISHED a session for every handshake: a session
// record and its index aliases written to the identity layer's process-wide
// mem:// session store, which nothing on the served path reads back and
// nothing ever detached. A placed daemon grew ~4.4 KB reachable from the store
// registry per served connection (rootdiag on g_store_reg; the registry census
// read 401 documents in that mem:// store after 400 connections), the bulk of
// fabric#22's RSS over its bar. The store daemon dropped the same detour for
// its own attach (RULED: RS-6, store_xsp_serve.v sx_attach_confirm).

const as_host_seed = '3333333333333333333333333333333333333333333333333333333333333333'
const as_host_did = 'did:key:z6Mkg49NtQR2LyYRDCQFK4w1VVHqhypZSSRo7HsyuN7SV7v5'
const as_client_seed = '5555555555555555555555555555555555555555555555555555555555555555'
const as_client_did = 'did:key:z6Mksp9sfVKVpWAi43niHLXfGQ5NdCTEoiycLmrLPehquVqK'

// as_aliases — the aliases every store open in this process holds, summed
// (the documents a store registry entry reaches are named by them)
fn as_aliases() int {
	mut n := 0
	for id in 1 .. 4096 {
		ms := store.store_lookup(id) or { continue }
		r := store.store_stdlib_builtin('store-list-aliases', [
			store.store_handle_element(id, ms),
		]) or { continue }
		if r.is_element() {
			n += r.element().items.len
		}
	}
	return n
}

fn as_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.cfg.identity_did = as_host_did
	srv.cfg.identity_seed = hex.decode(as_host_seed) or { panic(err) }
	srv.cfg.mutual = true
	srv.mounts['t'] = &FsMount{
		name:   'main'
		tenant: 't'
	}
	return srv
}

// as_attach — one served connection's whole handshake (M1 hello -> M2, M3
// prove -> M4) against the daemon's attach turn, as the reference client
// sends it; answers whether the connection is established
fn as_attach(mut srv FabricServer, conn_id int) bool {
	srv.conns[conn_id] = &FsConn{
		id:     conn_id
		open:   true
		handle: &NetHandle{}
	}
	mut c := srv.conns[conn_id] or { panic('no connection') }
	nonce := crypto_random_octets(32) or { panic(err) }
	eph_priv := crypto_random_octets(32) or { panic(err) }
	mut sk := eph_priv.clone()
	x25519_clamp(mut sk)
	m1 := xsp_auth_stdlib_builtin('xsp-auth-hello', [
		cx.mk_map([
			session_kv('nonce', bytes_node(nonce)),
			session_kv('eph', bytes_node(x25519_scalar_base_mult(sk))),
			session_kv('endpoint', crypto_string_node('xsp://127.0.0.1:1')),
			session_kv('offer-profiles', crypto_string_node('xap')),
			session_kv('offer-features', crypto_string_node('credit publish-batch resume rotate poll')),
			session_kv('did', crypto_string_node(as_client_did)),
		]),
	]) or { panic('xsp-auth-hello unavailable') }
	assert !is_err_value(m1), render_canonical(m1)
	srv.mu.lock()
	fs_attach_locked(mut srv, mut c, 0, m1)
	srv.mu.unlock()
	assert c.has_pend, 'hello was not answered with a challenge'
	m2 := cx.mk_element(c.pend_m2)
	m3 := xsp_auth_stdlib_builtin('xsp-auth-prove', [m1, m2,
		cx.mk_map([
		session_kv('eph-priv', bytes_node(eph_priv)),
		session_kv('attach', cx.mk_element(cx.Element{
			name:  'attach'
			items: [
				cx.mk_element(cx.Element{
					name:  'tenant'
					items: [crypto_string_node('t')]
				}),
				cx.mk_element(cx.Element{
					name:  'session'
					items: [crypto_string_node('mirror')]
				}),
			]
		})),
		session_kv('key', bytes_node(hex.decode(as_client_seed) or { panic(err) })),
	])]) or { panic('xsp-auth-prove unavailable') }
	assert !is_err_value(m3), render_canonical(m3)
	srv.mu.lock()
	fs_attach_locked(mut srv, mut c, 0, m3)
	srv.mu.unlock()
	for {
		c.out_pop() or { break }
	}
	ok := c.established && c.principal == as_client_did && c.tenant == 't'
	srv.conns.delete(conn_id)
	return ok
}

fn test_a_served_attach_keeps_nothing_in_the_store_registry_once_its_connection_is_gone() {
	mut srv := as_server()
	// the first attach may open what a process opens once (a cache's store)
	assert as_attach(mut srv, 1), 'the first attach did not establish'
	base := as_aliases()
	for i in 2 .. 52 {
		assert as_attach(mut srv, i), 'attach ${i} did not establish'
	}
	after := as_aliases()
	assert after == base, '50 served attaches left ${after - base} aliases in the store registry (${base} -> ${after}); a served connection must keep nothing once it is gone'
}
