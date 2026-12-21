// picoev_accept_lone_test.v — cx-platform-net#26: a listener's lone reactor
// accepts the whole backlog per wake-up. It used to accept one connection per
// loop turn, so a burst of 1,000 connections waited behind every handshake and
// request of each turn (a fresh one-reactor server's first burst: p99 ~700 ms,
// 10.5k req/s against Python 3.12's 32k). Here 100 connections wait in the
// listen queue before the reactor's first poll; they are all served, and the
// reactor takes them in a handful of wake-ups (one per connection before; the
// red side is a reactor without cx_accept_alone, whose lone wake count stays 0).
module main

import net
import time
import transport.picoev
import transport.picohttpparser

const conns = 100

struct LoneCtx {
	payload string
}

fn lone_callback_ok(data voidptr, req picohttpparser.Request, mut res picohttpparser.Response) {
	ctx := unsafe { &LoneCtx(data) }
	res.http_ok()
	res.plain()
	res.body('${ctx.payload}:${req.path}')
	res.end()
}

fn lone_listen() !(int, int) {
	for p in 28700 .. 28800 {
		fd := picoev.listen_socket(picoev.Config{
			port:   p
			family: .ip
			host:   '127.0.0.1'
		}) or { continue }
		return fd, p
	}
	return error('no free port in 28700..28799')
}

fn test_a_lone_reactor_takes_a_queued_burst_in_a_few_wake_ups() {
	listen_fd, port := lone_listen()!
	mut cs := []&net.TcpConn{}
	for _ in 0 .. conns {
		cs << net.dial_tcp('127.0.0.1:${port}')!
	}
	ctx := &LoneCtx{
		payload: 'lone-ok'
	}
	before := picoev.cx_accept_lone_wake_count()
	mut w := picoev.new_with_listen_fd_in(picoev.Config{
		port:      port
		family:    .ip
		host:      '127.0.0.1'
		cb:        lone_callback_ok
		user_data: ctx
	}, listen_fd, unsafe { nil }, 0)!
	w.cx_accept_alone()
	spawn w.serve()
	mut served := 0
	for i, mut c in cs {
		c.set_read_timeout(5 * time.second)
		c.write_string('GET /c${i} HTTP/1.1\r\nHost: x\r\n\r\n')!
		mut buf := []u8{len: 4096}
		mut got := ''
		for !got.contains('lone-ok:/c${i}') {
			n := c.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			got += buf[..n].bytestr()
		}
		if got.contains('lone-ok:/c${i}') {
			served++
		}
		c.close() or {}
	}
	wakes := picoev.cx_accept_lone_wake_count() - before
	eprintln('picoev_accept_lone: ${conns} queued connections, one reactor: ${served} served in ${wakes} accept wake-ups')
	assert served == conns, 'only ${served} of ${conns} connections were served'
	assert wakes > 0, 'the lone reactor never took the backlog path'
	assert wakes * 10 <= conns, '${wakes} accept wake-ups for ${conns} queued connections: one per connection'
}
