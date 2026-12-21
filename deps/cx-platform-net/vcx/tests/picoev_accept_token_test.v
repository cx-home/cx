// picoev_accept_token_test.v — cx-platform-net#25: on a shared listener, a
// connection wakes ONE reactor. Every reactor used to watch the listening
// descriptor, so each connection woke all of them and all but one accept()
// found nothing (EAGAIN): ~16 wake-ups per connection at a TLS listener's
// default of 16 reactors, ~310 us of kernel time per handshake on box-2. With
// the accept token only the holder watches it, and the holder passes the
// token on after each accept, so connections still spread over every reactor.
// The inbox is the default since; this test runs the token (CX_HTTP_ACCEPT=token).
// CX_HTTP_ACCEPT=shared restores the old model (the red side of this test).
module main

import net
import os
import time
import transport.picoev

const reactors = 8
const conns = 200

fn listen_in_band() !(int, int) {
	for p in 28500 .. 28600 {
		fd := picoev.listen_socket(picoev.Config{
			port:   p
			family: .ip
			host:   '127.0.0.1'
		}) or { continue }
		return fd, p
	}
	return error('no free port in 28500..28599')
}

fn test_a_connection_wakes_one_reactor() {
	// the inbox is the default accept model; this test keeps the token honest
	if os.getenv('CX_HTTP_ACCEPT') == '' {
		os.setenv('CX_HTTP_ACCEPT', 'token', true)
	}
	listen_fd, port := listen_in_band()!
	g := picoev.new_accept_group(listen_fd, reactors)
	if os.getenv('CX_HTTP_ACCEPT') != 'shared' {
		assert !isnil(g), 'this platform builds an accept-token group'
	}
	for i in 0 .. reactors {
		mut w := picoev.new_with_listen_fd_in(picoev.Config{ port: port, family: .ip, host: '127.0.0.1' },
			listen_fd, g, i)!
		spawn w.serve()
	}
	time.sleep(100 * time.millisecond)
	before := picoev.cx_accept_empty_count()
	for _ in 0 .. conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		// one connection at a time: every woken reactor has had its chance to
		// accept (or find nothing) before the next one arrives
		time.sleep(2 * time.millisecond)
		c.close() or {}
	}
	time.sleep(100 * time.millisecond)
	empty := picoev.cx_accept_empty_count() - before
	eprintln('picoev_accept_token: ${conns} connections, ${reactors} reactors: ${empty} empty accepts (${f64(empty) / conns:.2f} per connection)')
	// the shared model reads ~reactors-1 per connection; the token ~0
	assert empty * 10 <= conns, '${empty} empty accepts for ${conns} connections: the reactors all wake per connection'
}
