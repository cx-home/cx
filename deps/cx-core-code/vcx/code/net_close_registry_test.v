module code

import cx
import net

// cx-core-code#377: net_close_id closed a handle's sockets but never removed its id from
// g_net_reg, so every connection a process accepted or dialed kept its NetHandle (its read
// buffer, its socket objects, its TLS state) reachable for the life of the process — a
// served daemon grew ~5-7 KB per connection it closed. A close now removes the id from the
// live registry. A closed id still answers what it answered before (net.md §5: net-is-open
// false, net-local-addr / net-remote-addr a cached snapshot allowed after close, the state
// 'closed'), from a record that keeps those answers and nothing else: no buffer, no socket.

const close_reg_n = 400

// close_reg_pair dials the listener and accepts the connection: the dialed side and the
// accepted side, each registered as the core net prims register theirs, the accepted one
// with bytes in its read buffer (a request a server read and parsed).
fn close_reg_pair(mut l net.TcpListener, port int) (int, int) {
	c := net.dial_tcp('127.0.0.1:${port}') or { panic(err) }
	s := l.accept() or { panic(err) }
	dialed := net_register(&NetHandle{
		kind:      'socket'
		transport: 'tcp'
		state:     'open'
		is_open:   true
		local:     [NetAddr{
			host:   '127.0.0.1'
			port:   port
			family: 'ipv4'
			scheme: 'tcp'
		}]
		conn:      c
	})
	accepted := net_register(&NetHandle{
		kind:      'socket'
		transport: 'tcp'
		state:     'open'
		is_open:   true
		local:     [NetAddr{
			host:   '127.0.0.1'
			port:   port
			family: 'ipv4'
			scheme: 'tcp'
		}]
		remote:    NetAddr{
			host:   '127.0.0.1'
			port:   40000
			family: 'ipv4'
			scheme: 'tcp'
		}
		conn:      s
		rbuf:      []u8{len: 4096, init: `x`}
		eof:       true
	})
	return dialed, accepted
}

fn test_a_close_removes_the_id_from_the_live_registry() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	defer {
		l.close() or {}
	}
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	before := g_net_reg.len()
	for _ in 0 .. close_reg_n {
		d, a := close_reg_pair(mut l, port)
		net_close_id(a)
		net_close_id(d)
	}
	after := g_net_reg.len()
	assert after == before, '${close_reg_n} accepted + ${close_reg_n} dialed connections opened and closed: the live registry holds ${after} handles, ${before} before'
}

fn test_a_closed_id_still_answers_as_before() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	defer {
		l.close() or {}
	}
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	d, a := close_reg_pair(mut l, port)
	ha0 := net_lookup(a) or { panic('accepted id ${a} not registered') }
	hd0 := net_lookup(d) or { panic('dialed id ${d} not registered') }
	va := net_socket_element(a, ha0)
	vd := net_socket_element(d, hd0)
	net_close_id(a)
	net_close_id(d)
	// a second close of the same id stays the idempotent no-op it was (§3.7)
	net_close_id(a)
	// stage 2 (RULED design-connector45f 01:54 ET 12-08): a closed id keeps no record and
	// answers as an unknown id does — is-open false, is-eof true (net.md §2.5) — and the
	// net.md after-close reads come from the handle value
	assert net_lookup(a) == none
	assert net_lookup(d) == none
	la := net_handle_addr_snapshot(va, 'local')
	assert la.len == 1 && close_reg_addr_text(la[0]) == 'addr host=127.0.0.1 port=${port} family=ipv4', 'net-local-addr after close: ${la.map(close_reg_addr_text(it))}'
	ra := net_handle_addr_snapshot(va, 'remote')
	assert ra.len == 1 && close_reg_addr_text(ra[0]) == 'addr host=127.0.0.1 port=40000 family=ipv4', 'net-remote-addr after close: ${ra.map(close_reg_addr_text(it))}'
	assert net_handle_addr_snapshot(vd, 'remote').len == 0
	// the value carries the snapshot and nothing else: no buffer, no socket
	assert !render_node_pub(va).contains('xxxx'), render_node_pub(va)
	// a closed id never answers another handle, and an id never drawn is unknown
	assert net_lookup(2147483000) == none
}

// close_reg_addr_text spells an [addr] element's name and attributes, in order (cx.Node.str()
// answers only 'Node(Element)'; each _test.v compiles alone, so this file carries its own).
fn close_reg_addr_text(n cx.Node) string {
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
