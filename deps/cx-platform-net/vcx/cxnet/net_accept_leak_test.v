// net_accept_leak_test.v — cx-platform-net#28: net_accept_real closes the
// accepted descriptor when the socket setup after accept fails.
//
// A client that gives up while its connection waits in the listen backlog
// (connect, send, close with SO_LINGER {1, 0}) is still returned by accept(2)
// on macOS, and the setsockopt calls of V's set_sock() then fail EINVAL.
// TcpListener.accept() returned that error without closing the descriptor
// accept_only() had opened: one leaked descriptor per reset client, until the
// process hits its descriptor limit and every accept fails EMFILE.

module cxnet

import code
import cx
import net
import os
import time

struct AcceptLeakLinger {
	l_onoff  int
	l_linger int
}

fn accept_leak_err_message(n cx.Node) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'message' {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

fn accept_leak_open_fds() int {
	return (os.ls('/dev/fd') or { []string{} }).len
}

// accept_leak_reset_client connects, sends a few bytes and closes with an
// abortive close (SO_LINGER {1, 0}): the peer sees an RST, not a FIN.
fn accept_leak_reset_client(addr string) ! {
	mut c := net.dial_tcp(addr)!
	lin := AcceptLeakLinger{
		l_onoff:  1
		l_linger: 0
	}
	C.setsockopt(c.sock.handle, C.SOL_SOCKET, C.SO_LINGER, &lin, sizeof(AcceptLeakLinger))
	c.write_string('reset before accept\n')!
	c.close()!
}

fn test_accept_closes_the_descriptor_of_a_connection_reset_before_accept() {
	listener := net_listen_tcp_real(code.NetAddr{
		host:   '127.0.0.1'
		port:   0
		family: 'ipv4'
		scheme: 'tcp'
	})
	lid := code.net_handle_id(listener) or { panic('no listener: ${listener}') }
	mut lh := code.net_lookup(lid) or { panic('listener ${lid} not registered') }
	port := lh.listener.addr()!.port()!
	addr := '127.0.0.1:${port}'
	baseline := accept_leak_open_fds()

	n := 16
	for _ in 0 .. n {
		accept_leak_reset_client(addr)!
	}
	time.sleep(100 * time.millisecond)
	// Each reset connection is accepted (or refused) without keeping its descriptor.
	mut failed := 0
	for _ in 0 .. n {
		r := net_accept_real(mut lh)
		if id := code.net_handle_id(r) {
			// A platform that hands the reset connection over whole: close it.
			code.net_close_id(id)
		} else {
			failed++
			msg := accept_leak_err_message(r)
			assert msg.starts_with('E_NET: accept: '), 'the error is the one accept returned before: ${msg}'
		}
	}
	$if macos {
		assert failed > 0, 'macOS returns the reset connections from accept(2) and set_sock fails on them'
	}
	assert accept_leak_open_fds() == baseline, 'descriptors leaked by ${failed} failed accepts: ${accept_leak_open_fds() - baseline}'

	// A new connection is still accepted and served.
	mut client := net.dial_tcp(addr)!
	r := net_accept_real(mut lh)
	sid := code.net_handle_id(r) or { panic('accept after the resets failed: ${r}') }
	mut sh := code.net_lookup(sid) or { panic('socket ${sid} not registered') }
	sh.conn.write_string('pong\n')!
	mut buf := []u8{len: 16}
	got := client.read(mut buf)!
	assert buf[..got].bytestr() == 'pong\n'
	client.close()!
	code.net_close_id(sid)
	assert accept_leak_open_fds() == baseline, 'the open-descriptor count is back at its baseline'
	code.net_close_id(lid)
}
