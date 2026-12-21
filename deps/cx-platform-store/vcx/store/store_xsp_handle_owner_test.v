module store

import cxnet
import net
import time
import code {
	caps_set_all,
	is_err_value,
	net_close_id,
	net_handle_id,
	net_lookup,
	net_mut_handle,
}

// https://github.com/cx-home/cx-platform-store/issues/90 (TLS daemons crashed
// under load; the ASan stack names V's mbedtls buffer release, read and write
// resizing each other's buffers) led here to a narrower window on the same
// handle: a connection's reader freed the connection's handle (net_close_id:
// for TLS the mbedtls context) once its writer had left, or after a fixed 5 s
// wait if it had not. A writer still queued for srv.mu past that wait
// (sx_conn_wrote, behind a turn that holds the lock 12-40 s under load) then
// took the frames a closed V channel still yields and wrote them into the
// handle being freed. The handle is freed by whichever of the two leaves last,
// never on a timer.

fn ho_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

// ho_conn — a connection the daemon accepted, as store_xsp_accept_loop builds
// it, with no reader or writer thread; and the peer's end of it
fn ho_conn(mut srv StoreXspServer, port int) !(&SxConn, &net.TcpConn) {
	server := svc_listen('tcp://127.0.0.1:${port}')
	assert !svc_is_err(server), 'listen: ${svc_err_text(server)}'
	mut peer := net.dial_tcp('127.0.0.1:${port}')!
	mut lh := net_mut_handle(server) or { return error('no listener handle') }
	conn := cxnet.net_accept_real(mut lh)
	assert !is_err_value(conn), 'accept'
	net_id := net_handle_id(conn) or { return error('no connection id') }
	mut h := net_mut_handle(conn) or { return error('no connection handle') }
	h.read_deadline_ms = 1000
	srv.mu.lock()
	srv.next_conn++
	mut c := &SxConn{
		id:        srv.next_conn
		net_id:    net_id
		handle:    h
		out:       sx_out_queue()
		open:      true
		last_seen: sx_now_ms()
		heard:     u64(sx_now_ms())
		created:   sx_now_ms()
	}
	srv.conns[c.id] = c
	srv.mu.unlock()
	net_close_id(net_handle_id(server) or { -1 })
	return c, peer
}

fn ho_open(id int) bool {
	h := net_lookup(id) or { return false }
	return h.is_open
}

fn test_the_reader_does_not_free_the_handle_while_its_writer_has_not_left() {
	caps_set_all()
	mut srv := new_store_xsp_server(XspConfig{
		enabled:      true
		handshake_ms: 1000
	}, ServeContext{})
	port := ho_free_port()
	assert port != 0
	mut c, mut peer := ho_conn(mut srv, port)!
	assert ho_open(c.net_id)
	// no writer thread runs: the writer has not left (in the daemon, it waits
	// for srv.mu with frames still queued). The peer hangs up: the reader closes the connection and leaves
	peer.close() or {}
	t0 := time.now()
	sx_conn_reader(mut srv, mut c)
	waited := time.since(t0).milliseconds()
	assert ho_open(c.net_id), 'the reader freed the handle after ${waited} ms while its writer had not left'
	// the writer leaves (its queue ends): it is the last, and it frees the handle
	sx_conn_writer(mut srv, mut c)
	assert !ho_open(c.net_id), 'the last of the two to leave frees the handle'
}

fn test_a_reader_that_leaves_last_frees_the_handle_at_once() {
	caps_set_all()
	mut srv := new_store_xsp_server(XspConfig{
		enabled:      true
		handshake_ms: 1000
	}, ServeContext{})
	port := ho_free_port()
	assert port != 0
	mut c, mut peer := ho_conn(mut srv, port)!
	// the writer leaves first: its queue closed on teardown
	srv.mu.lock()
	sx_close_conn_locked(mut srv, c.id)
	srv.mu.unlock()
	sx_conn_writer(mut srv, mut c)
	assert ho_open(c.net_id), 'the writer left first: the reader still reads from the handle'
	peer.close() or {}
	t0 := time.now()
	sx_conn_reader(mut srv, mut c)
	assert !ho_open(c.net_id), 'the reader left last and freed the handle'
	assert time.since(t0).milliseconds() < 3000, 'the reader that leaves last does not wait out a timer'
}
