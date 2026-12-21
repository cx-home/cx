// picoev_accept_spread_test.v — cx-private#1869 (p99 at 128 connections): a
// shared listener spreads its keep-alive connections over its reactors. In
// inbox mode (cx-platform-net#25) the acceptor handed every connection to the
// LOWEST member waiting in its poll, and a member that has adopted its
// connection waits in its poll again at once — so connections that arrive one
// after another (wrk opening -c128) all landed on member 1 and stayed there for
// their whole life. The http-json-echo row at 128 connections then ran most of
// its reads and parses on one reactor (its CPU over 8 s of wrk -t4 -c128: 4.7 s
// against 1.7, 1.1 and 0.6 on the other three) and every connection on it
// waited behind the others' requests: p99 2.54 ms against Python's 1.60 (28
// gunicorn workers, ~4.6 connections each), at a higher throughput. Here 128
// connections are opened one after another, each answered before the next
// opens (the shape that packs them), and stay open; each reactor must hold
// close to its fair share (128 / 4 = 32). The red side is net b9114dd: all but
// a few on one reactor.
module main

import net
import os
import time
import transport.picoev
import transport.picohttpparser

const reactors = 4
const conns = 128

struct SpreadCtx {
	idx int
}

fn spread_callback(data voidptr, req picohttpparser.Request, mut res picohttpparser.Response) {
	ctx := unsafe { &SpreadCtx(data) }
	res.http_ok()
	res.plain()
	res.body('reactor=${ctx.idx};')
	res.end()
}

fn spread_listen() !(int, int) {
	for p in 28800 .. 28900 {
		fd := picoev.listen_socket(picoev.Config{
			port:   p
			family: .ip
			host:   '127.0.0.1'
		}) or { continue }
		return fd, p
	}
	return error('no free port in 28800..28899')
}

// ask sends one keep-alive request on `c` and answers the reactor that served it
// (-1: no answer).
fn ask(mut c net.TcpConn, path string) int {
	c.write_string('GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n') or { return -1 }
	mut buf := []u8{len: 4096}
	mut got := ''
	for !got.contains(';') {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got += buf[..n].bytestr()
	}
	i := got.index('reactor=') or { return -1 }
	return got[i + 8..].all_before(';').int()
}

fn test_keep_alive_connections_opened_one_after_another_spread_over_the_reactors() {
	os.unsetenv('CX_HTTP_ACCEPT')
	os.unsetenv('CX_HTTP_INBOX_BATCH')
	listen_fd, port := spread_listen()!
	g := picoev.new_accept_group(listen_fd, reactors)
	assert !isnil(g), 'this platform builds an accept group'
	for i in 0 .. reactors {
		ctx := &SpreadCtx{
			idx: i
		}
		mut w := picoev.new_with_listen_fd_in(picoev.Config{
			port:      port
			family:    .ip
			host:      '127.0.0.1'
			cb:        spread_callback
			user_data: ctx
		}, listen_fd, g, i)!
		spawn w.serve()
	}
	time.sleep(100 * time.millisecond) // every member reaches its poll
	mut cs := []&net.TcpConn{}
	mut held := []int{len: reactors}
	for i in 0 .. conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.set_read_timeout(5 * time.second)
		r := ask(mut c, '/c${i}')
		assert r >= 0 && r < reactors, 'connection ${i} was not answered'
		held[r]++
		cs << c
	}
	// the connections stay on the reactor that adopted them
	for i, mut c in cs {
		r := ask(mut c, '/again${i}')
		assert r >= 0, 'connection ${i} was not answered again'
	}
	for mut c in cs {
		c.close() or {}
	}
	fair := conns / reactors
	eprintln('picoev_accept_spread: ${conns} keep-alive connections opened one after another on ${reactors} reactors: ${held} (fair share ${fair})')
	for r, n in held {
		assert n <= fair + fair / 4, 'reactor ${r} holds ${n} of ${conns} connections (fair share ${fair}): ${held}'
		assert n >= fair - fair / 4, 'reactor ${r} holds ${n} of ${conns} connections (fair share ${fair}): ${held}'
	}
}
