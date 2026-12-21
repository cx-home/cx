module store

// cx-platform-store#55, the third cause: one connection that is gone before
// the daemon accepts it ended the listener's accept loop for good.
//
// A client that gives up while its connection waits in the listen backlog (the
// probe whose 10 s deadline lapsed while a load-time stall kept the accept
// thread from running) leaves a reset connection in the queue. accept(2) still
// returns it; the per-connection socket options the accept path sets next
// (SO_NOSIGPIPE, TCP_NODELAY) then fail EINVAL on macOS, and on Linux accept(2)
// itself may fail ECONNABORTED. Either way the accept returns an error value,
// and the store's accept loops took ANY error value for the listener's close:
// `break // listener closed (shutdown) or accept fault`. The XSP listener then
// accepted nothing more while the process stayed up and idle — every later
// attach queued in the backlog unanswered (75/128 on the hung 1 M daemon), and
// once the backlog filled, connect() itself hung (box-1's write-1 client).
//
// The rule now: an accept fault ends a loop only when the listener is closed
// (the shutdown watcher's close after the drain grace) or the loop was told to
// stop; a fault on one connection is that connection's, and the loop goes on.
import net
import sync.stdatomic
import time
import cx
import code {
	caps_set_all,
	net_close_id,
	net_handle_id,
}

fn C.setsockopt(sockfd i32, level i32, optname i32, optval voidptr, optlen u32) i32

@[heap]
struct AfStop {
mut:
	stop bool
	done bool
}

fn af_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

// af_reset_client connects, sends a few bytes and closes with SO_LINGER {1, 0}:
// an RST, the shape of a client that gave up before it was accepted.
fn af_reset_client(port int) {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	c.write_string('[m1]') or {}
	// struct linger { int l_onoff; int l_linger; } = {1, 0}
	lg := [i32(1), i32(0)]!
	r := C.setsockopt(i32(c.sock.handle), i32(C.SOL_SOCKET), i32(C.SO_LINGER), voidptr(&lg[0]),
		u32(8))
	assert r == 0, 'SO_LINGER on the test client'
	c.close() or {}
}

fn af_conns(mut srv StoreXspServer) int {
	// cx-platform-store#139 (DESIGN-139b A): the accept loop numbers its connections without
	// srv.mu
	return int(stdatomic.load_u64(&srv.conn_seq))
}

// af_has_peer answers whether the server holds an accepted connection whose
// peer is the client's local port `port` (cx-platform-store#72: on Linux
// accept() hands over the connection reset in the backlog too, as a socket
// whose first read fails, so the accept count after the reset one reads 1 or 2
// by the order of that close and the next accept; the client's own
// connection is what the test asks for)
fn af_has_peer(mut srv StoreXspServer, port int) bool {
	srv.mu.lock()
	defer {
		srv.mu.unlock()
	}
	for _, c in srv.conns {
		if c.handle == unsafe { nil } || c.handle.conn == unsafe { nil } {
			continue
		}
		a := c.handle.conn.peer_addr() or { continue }
		p := a.port() or { continue }
		if int(p) == port {
			return true
		}
	}
	return false
}

// The hung daemon's shape, in process: the reset connection is in the backlog
// before the loop's first accept; a NEW attach after it must be accepted inside
// the handshake budget, and the loop must still end when told to stop.
fn test_xsp_accept_loop_serves_a_new_connection_after_a_reset_one() {
	caps_set_all()
	port := af_free_port()
	assert port != 0
	server := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(server), 'listen: ${svc_err_text(server)}'
	af_reset_client(port)
	time.sleep(100 * time.millisecond)
	mut srv := new_store_xsp_server(XspConfig{
		enabled:      true
		addr:         '127.0.0.1:${port}'
		handshake_ms: 1000
	}, ServeContext{})
	mut flag := &AfStop{}
	spawn fn [mut srv, server, mut flag] () {
		store_xsp_accept_loop(mut srv, server, fn [flag] () bool {
			return flag.stop
		})
		flag.done = true
	}()
	mut c2 := net.dial_tcp('127.0.0.1:${port}') or { panic('dial 2: ${err}') }
	c2_port := int((c2.addr() or { panic('c2 addr: ${err}') }).port() or { panic('c2 port: ${err}') })
	deadline := time.now().unix_milli() + xsp_handshake_budget_ms
	for time.now().unix_milli() < deadline && !af_has_peer(mut srv, c2_port) {
		time.sleep(20 * time.millisecond)
	}
	// the reset connection is accepted too on Linux (1 or 2 accepts), never on
	// macOS (1): the new connection itself must be among them
	assert af_has_peer(mut srv, c2_port), 'a new connection after a reset one was not accepted inside xsp_handshake_budget_ms (${xsp_handshake_budget_ms} ms): the accept loop ended on the reset connection (accepts ${af_conns(mut srv)}, accept-loop alive: ${!flag.done})'
	assert af_conns(mut srv) in [1, 2], 'accepts after a reset connection and a new one: ${af_conns(mut srv)}'
	c2.close() or {}
	// the stop path still ends the loop: the next accept returns to a stop
	flag.stop = true
	mut c3 := net.dial_tcp('127.0.0.1:${port}') or { panic('dial 3: ${err}') }
	stop_by := time.now().unix_milli() + 3000
	for time.now().unix_milli() < stop_by && !flag.done {
		time.sleep(20 * time.millisecond)
	}
	assert flag.done, 'the accept loop did not end when told to stop'
	c3.close() or {}
	net_close_id(net_handle_id(server) or { -1 })
}

// The one predicate every accept loop now asks on a fault: true only for a
// listener that is gone (closed by the shutdown watcher) or a stop request.
fn test_an_accept_fault_ends_a_loop_only_for_a_closed_listener_or_a_stop() {
	caps_set_all()
	port := af_free_port()
	assert port != 0
	server := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(server), 'listen: ${svc_err_text(server)}'
	never := fn () bool {
		return false
	}
	always := fn () bool {
		return true
	}
	assert !svc_accept_fault_ends_loop(server, never), 'an open listener survives a per-connection fault'
	assert svc_accept_fault_ends_loop(server, always), 'a stop request ends the loop'
	net_close_id(net_handle_id(server) or { -1 })
	assert svc_accept_fault_ends_loop(server, never), 'a closed listener ends the loop'
	assert svc_accept_fault_ends_loop(cx.mk_scalar_node(cx.ScalarNode{}), never), 'no listener handle ends the loop'
}
