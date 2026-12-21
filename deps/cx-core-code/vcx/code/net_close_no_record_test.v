module code

import cx

// cx-core-code#377 stage 2 (the issue's end state, RULED design-connector45f 01:54 ET 12-08):
// a closed connection keeps NO record in the process. Stage 1 moved a closed id out of the
// live registry into a small closed record — still one record per connection for the life
// of a server. Now a closed id answers as an unknown one does, and what net.md keeps
// readable after close travels with the handle VALUE: the §3 address snapshot (local-addr /
// remote-addr "allowed after close") is written onto the [socket] / [listener] element when
// the handle is built — h.local and h.remote are never reassigned afterwards. The one
// residual is a ws / sse CLIENT session: ws-state / sse-state read its close code, heartbeat
// count and last event id after close, counters that move while it is open; it keeps those
// three (a few dozen bytes), bounded by the sessions a process dials, never by the
// connections a server accepts.

fn no_record_addr(port int) NetAddr {
	return NetAddr{
		host:   '127.0.0.1'
		port:   port
		family: 'ipv4'
		scheme: 'tcp'
	}
}

// no_record_cycle opens and closes n accepted-shaped and n dialed-shaped handles, each
// with a read buffer and its addresses, as a served daemon's connections carry them.
fn no_record_cycle(n int) {
	for i in 0 .. n {
		d := net_register(&NetHandle{
			kind:      'socket'
			transport: 'tcp'
			state:     'open'
			is_open:   true
			local:     [no_record_addr(5000)]
			rbuf:      []u8{len: 512}
		})
		a := net_register(&NetHandle{
			kind:      'socket'
			transport: 'tcp'
			state:     'open'
			is_open:   true
			local:     [no_record_addr(5000)]
			remote:    no_record_addr(40000 + i % 20000)
			rbuf:      []u8{len: 4096}
			eof:       true
		})
		net_close_id(a)
		net_close_id(d)
	}
}

// no_record_live_bytes is the live heap after a collection — the issue's 'marked' (under
// vgc heap_size - free_bytes is heap_live; gc_memory_use is the arenas' high-water, which a
// freed record never lowers)
fn no_record_live_bytes() i64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size) - i64(u.free_bytes)
}

fn test_closed_connections_keep_no_record() {
	before := g_net_reg.len()
	no_record_cycle(100)
	m100 := no_record_live_bytes()
	no_record_cycle(9900)
	m10k := no_record_live_bytes()
	assert g_net_reg.len() == before
	grown := m10k - m100
	assert grown <= 64 * 1024, '10,000 accepted + 10,000 dialed connections opened and closed: the live heap grew ${grown} bytes over the first 100 (bar 65536)'
}

fn test_a_closed_id_answers_as_an_unknown_one() {
	id := net_register(&NetHandle{
		kind:      'socket'
		transport: 'tcp'
		state:     'open'
		is_open:   true
		local:     [no_record_addr(5000)]
	})
	assert net_lookup(id) != none
	net_close_id(id)
	assert net_lookup(id) == none
	// close stays idempotent (§3.7)
	net_close_id(id)
	assert net_lookup(id) == none
}

fn test_a_closed_handle_value_answers_its_address_snapshot() {
	h := &NetHandle{
		kind:      'socket'
		transport: 'tcp'
		state:     'open'
		is_open:   true
		local:     [no_record_addr(5001)]
		remote:    no_record_addr(40001)
	}
	id := net_register(h)
	sock := net_socket_element(id, h)
	net_close_id(id)
	local := net_handle_addr_snapshot(sock, 'local')
	assert local.len == 1, 'local-addr of a closed socket value: ${local}'
	assert net_close_addr_text(local[0]) == 'addr host=127.0.0.1 port=5001 family=ipv4', net_close_addr_text(local[0])
	remote := net_handle_addr_snapshot(sock, 'remote')
	assert remote.len == 1, 'remote-addr of a closed socket value: ${remote}'
	assert net_close_addr_text(remote[0]) == 'addr host=127.0.0.1 port=40001 family=ipv4', net_close_addr_text(remote[0])
	// a handle never connected has no remote snapshot (the empty node-set)
	l := &NetHandle{
		kind:      'listener'
		transport: 'tcp'
		state:     'listening'
		is_open:   true
		local:     [no_record_addr(5002), no_record_addr(5003)]
	}
	lid := net_register(l)
	lst := net_socket_element(lid, l)
	net_close_id(lid)
	assert net_handle_addr_snapshot(lst, 'local').len == 2
	assert net_handle_addr_snapshot(lst, 'remote').len == 0
}

// net_close_addr_text spells an [addr] element's name and attributes, in order — what the
// snapshot asserts compare (cx.Node.str() answers only 'Node(Element)', which every element shares).
fn net_close_addr_text(n cx.Node) string {
	if !n.is_element() {
		return 'not an element'
	}
	e := n.element()
	mut parts := [e.name]
	for a in e.attrs {
		parts << '${a.name}=${cx.scalar_value_str_public(a.value)}'
	}
	return parts.join(' ')
}

fn no_record_attr(n cx.Node, name string) string {
	for a in n.element().attrs {
		if a.name == name {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

// no_record_ws_session dials-and-closes one ws client session shaped as the client's
// ws-connect leaves it: the [ws-conn role=client] value, a peer Close code and heartbeats.
fn no_record_ws_session(role string, close_code int) cx.Node {
	h := &NetHandle{
		kind:      'socket'
		transport: 'tcp'
		state:     'open'
		is_open:   true
		local:     [no_record_addr(5004)]
		rbuf:      []u8{len: 1024}
	}
	id := net_register(h)
	conn := http_ws_conn_node(id, role, 'ws://127.0.0.1:5004/', '', cx.mk_empty_map())
	mut hm := net_lookup(id) or { panic('ws handle ${id} not registered') }
	hm.ws_close_code = close_code
	hm.ws_heartbeats = 3
	net_close_id(id)
	return conn
}

fn test_a_closed_ws_client_session_keeps_only_its_state() {
	conn := no_record_ws_session('client', 1001)
	st := http_ws_state_impl([conn])
	assert no_record_attr(st, 'open') == 'false'
	assert no_record_attr(st, 'close') == '1001', 'ws-state close= after close: ${st.str()}'
	assert no_record_attr(st, 'heartbeats') == '3', 'ws-state heartbeats= after close: ${st.str()}'
	// a SERVER's accepted ws connection keeps nothing
	sconn := no_record_ws_session('server', 1000)
	sid := net_handle_id(sconn) or { panic('no fd') }
	assert net_lookup(sid) == none
	// growth: 1,000 client sessions dialed and closed, at most 64 bytes a session
	for _ in 0 .. 100 {
		no_record_ws_session('client', 1000)
	}
	m0 := no_record_live_bytes()
	for _ in 0 .. 1000 {
		no_record_ws_session('client', 1000)
	}
	m1 := no_record_live_bytes()
	assert m1 - m0 <= 64 * 1000, '1,000 ws client sessions dialed and closed: the live heap grew ${m1 - m0} bytes (bar 64 a session)'
}
