// picoev_accept_inbox_test.v — cx-platform-net#25: a burst on a shared
// listener wakes no reactor for nothing, and every connection is served.
// With the accept token, a poll that saw 64+ connections waiting opened the
// herd: every reactor watched the listening descriptor again, each connection
// woke all of them and the losers' accept() found nothing (EAGAIN). In inbox
// mode one acceptor drains the backlog and hands each connection to a member
// through its inbox, so no accept() finds nothing while the backlog lasts.
// CX_HTTP_ACCEPT=token is the red side of this test (empty accepts > 0).
module main

import net
import os
import time
import transport.picoev
import transport.picohttpparser

const reactors = 8
const conns = 100

struct InboxCtx {
	payload string
}

fn inbox_callback_ok(data voidptr, req picohttpparser.Request, mut res picohttpparser.Response) {
	ctx := unsafe { &InboxCtx(data) }
	res.http_ok()
	res.plain()
	res.body('${ctx.payload}:${req.path}')
	res.end()
}

fn inbox_listen() !(int, int) {
	for p in 28600 .. 28700 {
		fd := picoev.listen_socket(picoev.Config{
			port:   p
			family: .ip
			host:   '127.0.0.1'
		}) or { continue }
		return fd, p
	}
	return error('no free port in 28600..28699')
}

fn test_a_burst_wakes_no_reactor_for_nothing_and_every_connection_is_served() {
	inbox_burst('')!
}

// CX_HTTP_INBOX_BATCH=16: one idle member takes up to 16 connections of a
// wake-up's batch (net#25, the spread term); every connection is still served.
fn test_a_batch_kept_on_fewer_members_serves_every_connection() {
	inbox_burst('16')!
}

fn inbox_burst(batch string) ! {
	if os.getenv('CX_HTTP_ACCEPT') == '' {
		os.setenv('CX_HTTP_ACCEPT', 'inbox', true)
	}
	// '': the default batch (K follows the measured handshake step)
	if batch == '' {
		os.unsetenv('CX_HTTP_INBOX_BATCH')
	} else {
		os.setenv('CX_HTTP_INBOX_BATCH', batch, true)
	}
	listen_fd, port := inbox_listen()!
	// the burst: every connection waits in the listen queue before any
	// reactor polls, so the first poll sees the whole backlog (> 64)
	mut cs := []&net.TcpConn{}
	for _ in 0 .. conns {
		cs << net.dial_tcp('127.0.0.1:${port}')!
	}
	ctx := &InboxCtx{
		payload: 'inbox-ok'
	}
	g := picoev.new_accept_group(listen_fd, reactors)
	assert !isnil(g), 'this platform builds an accept group'
	before := picoev.cx_accept_empty_count()
	for i in 0 .. reactors {
		mut w := picoev.new_with_listen_fd_in(picoev.Config{
			port:      port
			family:    .ip
			host:      '127.0.0.1'
			cb:        inbox_callback_ok
			user_data: ctx
		}, listen_fd, g, i)!
		spawn w.serve()
	}
	mut served := 0
	for i, mut c in cs {
		c.set_read_timeout(5 * time.second)
		c.write_string('GET /c${i} HTTP/1.1\r\nHost: x\r\n\r\n')!
		mut buf := []u8{len: 4096}
		mut got := ''
		for !got.contains('inbox-ok:/c${i}') {
			n := c.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			got += buf[..n].bytestr()
		}
		if got.contains('inbox-ok:/c${i}') {
			served++
		}
		c.close() or {}
	}
	empty := picoev.cx_accept_empty_count() - before
	eprintln('picoev_accept_inbox: a burst of ${conns} connections on ${reactors} reactors (CX_HTTP_ACCEPT=${os.getenv('CX_HTTP_ACCEPT')}, CX_HTTP_INBOX_BATCH=${os.getenv('CX_HTTP_INBOX_BATCH')}): ${served} served, ${empty} empty accepts')
	assert served == conns, 'only ${served} of ${conns} connections were served'
	assert empty == 0, '${empty} empty accepts in a burst of ${conns}: reactors woke for connections another one took'
}
