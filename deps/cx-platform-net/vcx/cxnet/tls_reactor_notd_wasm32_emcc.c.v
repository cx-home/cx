module cxnet

import os
import net
import net.mbedtls
import transport.picoev
import transport.picohttpparser

// tls_reactor — TLS terminated on the picoev reactors (cx-platform-net#17,
// cx-platform-xap#20's 1k/10k-connection rows; integrator ruling 11:38Z 10-10).
//
// A `tls://` listener runs on the same shared reactors as cleartext (the
// default; CX_TLS_REACTOR=0 restores the thread path): no thread per HTTP/1.1
// connection. The handshake is a connection state
// the reactor steps on each event (nonblocking bio, any descriptor number),
// requests are read DECRYPTED into picoev's request buffer and parsed by the
// same picohttpparser path, and every response or SSE write on the descriptor
// (write_all_fd, Response.end) is encrypted under the connection's mutex
// (cx_tls_reactor.h). The listener offers ALPN h2 and http/1.1: an h2
// connection leaves the reactor after its handshake for its own h2 thread
// (slice B, below). Pipelined requests inside one TLS read are not split (no
// browser pipelines HTTP/1.1).

#include "@DIR/cx_tls_reactor.h"

struct C.cx_tls_server {}

fn C.cx_tls_server_new(cert &char, key &char, alpn &char, tickets_from voidptr, err &int) &C.cx_tls_server
fn C.cx_tls_fd_attach(srv voidptr, fd int) int
fn C.cx_tls_fd_detach(fd int)
fn C.cx_tls_fd_handshake(fd int) int
fn C.cx_tls_fd_read(fd int, buf &u8, len int) int
fn C.cx_tls_fd_write(fd int, buf voidptr, n int, stall_ms int) int
fn C.cx_tls_fd_write_tx(fd int, buf voidptr, n int, stall_ms int) int
fn C.cx_tls_fd_flush(fd int)
fn C.cx_tls_fd_shut_after(fd int) int
fn C.cx_tls_fd_alpn(fd int) &char
fn C.cx_tls_fd_pending(fd int) int
fn C.cx_tls_fd_buffered(fd int) int
fn C.cx_tls_handshake_count() u64
fn C.cx_tls_resumed_count() u64
fn C.cx_send_guarded(fd int, buf voidptr, n usize) i64
fn C.cx_send_guard_peak() int
fn C.cx_send_guard_reset()
fn C.cx_send_guard_serial() int

// send_guard_peak answers the most socket sends the serve path had in flight
// at once since send_guard_reset — 1 where they are serialized (darwin,
// cx_send_guard.h, cx-platform-xap#20); send_guard_serial says whether they are.
pub fn send_guard_peak() int {
	return C.cx_send_guard_peak()
}

// tls_handshake_stats answers the TLS server handshakes this process completed
// and how many of them resumed a session from a ticket (no private-key
// operation, cx-platform-net#21).
pub fn tls_handshake_stats() (u64, u64) {
	return C.cx_tls_handshake_count(), C.cx_tls_resumed_count()
}

pub fn send_guard_reset() {
	C.cx_send_guard_reset()
}

pub fn send_guard_serial() bool {
	return C.cx_send_guard_serial() != 0
}

// TlsReactorSpec names a TLS listener's identity for spawn_reactors (empty
// cert: cleartext).
struct TlsReactorSpec {
	cert string
	key  string
	alpn string
}

// tls_reactor_enabled — TLS on the reactors is the DEFAULT (cx-platform-xap#20:
// the thread-per-connection path holds a thread and, before the release-
// buffers fork, ~33 KB of record buffers per connection, and refuses past
// cx_tls_conn_cap = 256). CX_TLS_REACTOR=0 (or false/off) keeps the thread
// path, a deploy-time ops switch like CX_HTTP_N.
fn tls_reactor_enabled() bool {
	v := os.getenv('CX_TLS_REACTOR').trim_space().to_lower()
	return !(v == '0' || v == 'false' || v == 'off')
}

fn tls_reactor_attach(srv voidptr, fd int) bool {
	return C.cx_tls_fd_attach(srv, fd) == 0
}

fn tls_reactor_handshake(fd int) int {
	return C.cx_tls_fd_handshake(fd)
}

fn tls_reactor_read(fd int, buf &u8, len int) int {
	r := C.cx_tls_fd_read(fd, buf, len)
	return if r == -2 { -1 } else { r }
}

// tls_reactor_buffered — records the recv bio read ahead that no event will
// announce (cx-platform-net#29)
fn tls_reactor_buffered(fd int) int {
	return C.cx_tls_fd_buffered(fd)
}

fn tls_reactor_detach(fd int) {
	C.cx_tls_fd_detach(fd)
}

fn tls_reactor_resp_write(fd int, buf voidptr, n int) int {
	return C.cx_tls_fd_write(fd, buf, n, 5000)
}

// tls_reactor_write_all — write_all_fd's TLS half: true when `fd` is a TLS
// descriptor and all of `data` went out; `handled` false when it is not TLS.
fn tls_reactor_write_all(fd int, data string) (bool, bool) {
	if picoev.cx_fd_tls_state(fd) == 0 {
		return false, false
	}
	r := C.cx_tls_fd_write_tx(fd, data.str, data.len, 5000)
	if r == -2 {
		return false, false
	}
	return true, r == data.len
}

// tls_reactor_server builds one reactor's TLS server context and installs
// the reactor hooks (idempotent). `tickets_from`: nil for a listener's first
// reactor (it owns the listener's session-ticket keys), that first context for
// the others (they share its keys, so a reconnect resumes on any reactor).
fn tls_reactor_server(cert string, key string, alpn string, tickets_from voidptr) !voidptr {
	if picoev.max_fds > 65536 {
		return error('tls reactor: picoev.max_fds ${picoev.max_fds} exceeds the TLS descriptor table (65536)')
	}
	mut err := 0
	srv := C.cx_tls_server_new(&char(cert.str), &char(key.str), &char(alpn.str), tickets_from, &err)
	if isnil(srv) {
		return error('tls reactor: certificate/key/config failed (mbedtls ${err})')
	}
	picoev.cx_set_tls_hooks(picoev.CxTlsHooks{
		attach:    tls_reactor_attach
		handshake: tls_reactor_handshake
		read:      tls_reactor_read
		buffered:  tls_reactor_buffered
		detach:    tls_reactor_detach
		h2:        tls_reactor_is_h2
		handoff:   tls_reactor_h2_handoff
	})
	picohttpparser.cx_set_tls_resp_write(tls_reactor_resp_write)
	return voidptr(srv)
}

// ── slice B: h2 over reactor-terminated TLS (cx-platform-xap#20) ────────────
//
// The reactor offers ALPN "h2,http/1.1". A connection that negotiates h2 is
// handed off once its handshake is done: picoev lets go of the descriptor and
// h2s_serve_conn serves it on its own thread over the SAME ssl context
// (H2Wire's descriptor mode), exactly as a thread-accepted h2 connection is
// served. HTTP/1.1 connections, which carry the 1k/10k keep-alive rows, stay
// on the reactors. h2 multiplexes a client's streams on one connection, so h2
// threads are one per client, bounded by the same cap as the thread path
// (cx_tls_conn_cap).

fn tls_reactor_is_h2(fd int) bool {
	p := C.cx_tls_fd_alpn(fd)
	return !isnil(p) && unsafe { cstring_to_vstring(p) } == 'h2'
}

fn tls_reactor_h2_handoff(fd int, user_data voidptr) {
	if C.atomic_load_u32(&cx_tls_conn_count) >= cx_tls_conn_cap {
		// over the cap: refuse loudly (close), as tls_accept_loop does
		picoev.cx_tls_release_handed_off(fd)
		C.close(fd)
		return
	}
	C.atomic_fetch_add_u32(&cx_tls_conn_count, 1)
	spawn tls_reactor_h2_thread(fd, unsafe { &ListenerHandler(user_data) })
}

fn tls_reactor_h2_thread(fd int, h &ListenerHandler) {
	defer {
		C.atomic_fetch_sub_u32(&cx_tls_conn_count, 1)
	}
	peer := listener_peer(fd)
	mut w := H2Wire{
		fd: fd
	}
	h2s_serve_conn(mut w, h, peer)
}

// H2Wire is the h2 server loop's byte transport: an mbedtls.SSLConn its
// thread accepted (ssl), or a descriptor whose TLS a reactor terminated and
// handed over after an h2 ALPN (fd, the ssl context in cx_tls_reactor.h).
struct H2Wire {
mut:
	ssl &mbedtls.SSLConn = unsafe { nil }
	fd  int              = -1
}

fn (mut w H2Wire) write(b []u8) ! {
	if !isnil(w.ssl) {
		w.ssl.write(b)!
		return
	}
	if C.cx_tls_fd_write(w.fd, b.data, b.len, 5000) != b.len {
		return error('h2: TLS write failed')
	}
}

// read answers > 0 bytes; a timeout-coded error when nothing is there now
// (tls_err_is_timeout: the loop goes on), any other error when the
// connection is gone; 0 when the peer closed.
fn (mut w H2Wire) read(mut b []u8) !int {
	if !isnil(w.ssl) {
		return w.ssl.read(mut b)
	}
	r := C.cx_tls_fd_read(w.fd, b.data, b.len)
	if r > 0 || r == 0 {
		return r
	}
	if r == -1 && C.errno == C.EAGAIN {
		return error_with_code('h2: nothing to read now (timed out)', net.err_timed_out_code)
	}
	return error('h2: TLS read failed')
}

// wait_readable — see h2_wait_readable; the descriptor mode asks the ssl
// context first, then polls the socket and the wake pipe.
fn (mut w H2Wire) wait_readable(wake &H2Wake, timeout_ms int) bool {
	if !isnil(w.ssl) {
		return h2_wait_readable(mut w.ssl, wake, timeout_ms)
	}
	if C.cx_tls_fd_pending(w.fd) > 0 {
		return true
	}
	$if windows {
		return true
	}
	if wake.r < 0 {
		mut one := [C.pollfd{
			fd:     w.fd
			events: i16(C.POLLIN)
		}]!
		return C.poll(&one[0], 1, timeout_ms) > 0
	}
	mut fds := [C.pollfd{
		fd:     w.fd
		events: i16(C.POLLIN)
	}, C.pollfd{
		fd:     wake.r
		events: i16(C.POLLIN)
	}]!
	r := C.poll(&fds[0], 2, timeout_ms)
	if r <= 0 {
		return false
	}
	return fds[0].revents != 0
}

// shutdown — close_notify, then the ssl context; a handed-off descriptor is
// released (its TLS state cleared) and closed here, by its last owner.
fn (mut w H2Wire) shutdown() {
	if !isnil(w.ssl) {
		w.ssl.shutdown() or {}
		return
	}
	picoev.cx_tls_release_handed_off(w.fd)
	C.close(w.fd)
	w.fd = -1
}
