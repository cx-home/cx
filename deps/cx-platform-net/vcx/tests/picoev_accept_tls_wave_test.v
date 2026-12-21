// picoev_accept_tls_wave_test.v — cx-platform-net#29: a wave of TLS
// connections stays on the reactors it needs.
//
// box-p (1,000-client TLS 1.3 waves, ECDSA P-256, cx at its default 16 reactors
// against Python's 4 processes; cells box-p-rc02v / box-p-rc11v, net 95c2f06b):
// server CPU per handshake 237.9 us against 214.4 (full) and 218.3 against
// 186.8 (resumed), kernel time 82.9 us against 37.0. The same wave on 4
// reactors read 172-185 us (box-p-n29slw). The inbox spread (cx-private#1869)
// counted a connection as its member's from the moment it was accepted, and a
// member more than 3 connections over the emptiest took no more — so a wave of
// 1,000 connections still in their handshakes was dealt over all 15 serving
// members however few of them were busy, and every member slept and woke
// between nearly every event. A connection in its TLS handshake is work its
// member is doing now, which the idle signal already sees (a busy member takes
// no connection while an idle one can); the spread now counts a TLS connection
// once its handshake is done (a member busy with handshakes still takes none,
// and a group with no idle member still falls back on the member with the
// fewest connections of any kind) — what it balances is the connections
// members hold, the #1869 case. With the bound lifted, the same wave on 16 reactors
// read 165-197 us (box-p-n29slw, CX_HTTP_INBOX_SLACK=1000).
//
// The handshake here is a stand-in (the hooks picoev calls, a one-byte 'H'
// finishing it): picoev holds no TLS code, and what is under test is where the
// acceptor deals the connections, not mbedtls.
module main

import net
import os
import time
import transport.picoev
import transport.picohttpparser

const wave_reactors = 4
const wave_conns = 32

struct WaveCtx {
	idx int
}

fn wave_callback(data voidptr, req picohttpparser.Request, mut res picohttpparser.Response) {
	ctx := unsafe { &WaveCtx(data) }
	res.http_ok()
	res.plain()
	res.body('reactor=${ctx.idx};')
	res.end()
}

fn fake_attach(_srv voidptr, _fd int) bool {
	return true
}

// wave_step_us[0]: microseconds of CPU the stand-in ClientHello step spins
// (0: none) — a real step (an ECDSA signature, a key exchange) keeps its
// member busy while the next connections of a burst arrive.
const wave_step_us = []u64{len: 1}

fn spin_step() {
	us := wave_step_us[0]
	if us == 0 {
		return
	}
	t0 := time.sys_mono_now()
	for time.sys_mono_now() - t0 < us * 1000 {
	}
}

// fake_handshake: done once the client's 'H' arrives, waiting before it; a
// 'C' (the ClientHello) is a step that costs wave_step_us and goes on.
fn fake_handshake(fd int) int {
	mut b := u8(0)
	n := C.recv(fd, &b, 1, 0)
	if n == 1 {
		if b == `C` {
			spin_step()
			return 1
		}
		return if b == `H` { 0 } else { -1 }
	}
	if n < 0 && (C.errno == C.EAGAIN || C.errno == C.EWOULDBLOCK) {
		return 1
	}
	return -1
}

fn fake_read(fd int, buf &u8, len int) int {
	return int(C.recv(fd, buf, usize(len), 0))
}

fn fake_detach(_fd int) {}

fn wave_group() !(&picoev.CxAcceptGroup, int) {
	os.unsetenv('CX_HTTP_ACCEPT')
	os.unsetenv('CX_HTTP_INBOX_BATCH')
	picoev.cx_set_tls_hooks(picoev.CxTlsHooks{
		attach:    fake_attach
		handshake: fake_handshake
		read:      fake_read
		detach:    fake_detach
	})
	mut listen_fd := -1
	mut port := 0
	for p in 29000 .. 29100 {
		listen_fd = picoev.listen_socket(picoev.Config{
			port:   p
			family: .ip
			host:   '127.0.0.1'
		}) or { continue }
		port = p
		break
	}
	if listen_fd < 0 {
		return error('no free port in 29000..29099')
	}
	g := picoev.new_accept_group(listen_fd, wave_reactors)
	assert !isnil(g), 'this platform builds an accept group'
	srv := &WaveCtx{
		idx: -1
	} // the stand-in server context: set, so every accepted connection handshakes
	for i in 0 .. wave_reactors {
		ctx := &WaveCtx{
			idx: i
		}
		mut w := picoev.new_with_listen_fd_in(picoev.Config{
			port:      port
			family:    .ip
			host:      '127.0.0.1'
			cb:        wave_callback
			user_data: ctx
			tls:       voidptr(srv)
		}, listen_fd, g, i)!
		spawn w.serve()
	}
	time.sleep(100 * time.millisecond) // every member reaches its poll
	return g, port
}

// finish completes `c`'s handshake (when `hs`) and asks one request; it answers
// the reactor that served it (-1: no answer).
fn finish(mut c net.TcpConn, hs bool, path string) int {
	pre := if hs { 'H' } else { '' }
	c.write_string('${pre}GET ${path} HTTP/1.1\r\nHost: x\r\n\r\n') or { return -1 }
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

fn sum(xs []u64) u64 {
	mut s := u64(0)
	for x in xs {
		s += x
	}
	return s
}

fn test_a_tls_wave_still_handshaking_stays_on_the_reactors_that_keep_up() {
	g, port := wave_group()!
	mut cs := []&net.TcpConn{}
	for _ in 0 .. wave_conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.set_read_timeout(5 * time.second)
		cs << c
		time.sleep(2 * time.millisecond) // one after another, the members idle between them
	}
	time.sleep(100 * time.millisecond)
	mut held := []int{len: wave_reactors}
	for i, mut c in cs {
		r := finish(mut c, true, '/w${i}')
		assert r >= 0 && r < wave_reactors, 'connection ${i} was not answered'
		held[r]++
	}
	time.sleep(50 * time.millisecond)
	done := g.live_spread()
	for mut c in cs {
		c.close() or {}
	}
	used := held.filter(it > 0).len
	eprintln('picoev_accept_tls_wave: ${wave_conns} TLS connections accepted while handshaking, one after another, on ${wave_reactors} idle reactors: served by ${held}; counted ${done} after their handshakes')
	assert sum(done) == u64(wave_conns), 'every connection counts as its member\'s: ${done}'
	assert used <= 2, 'a wave that idle reactors keep up with was dealt over ${used} of ${wave_reactors}: ${held}'
}

fn test_tls_keep_alive_connections_opened_one_after_another_still_spread() {
	g, port := wave_group()!
	mut cs := []&net.TcpConn{}
	mut held := []int{len: wave_reactors}
	for i in 0 .. wave_conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.set_read_timeout(5 * time.second)
		r := finish(mut c, true, '/k${i}')
		assert r >= 0 && r < wave_reactors, 'connection ${i} was not answered'
		held[r]++
		cs << c
	}
	spread := g.live_spread()
	for mut c in cs {
		c.close() or {}
	}
	fair := wave_conns / wave_reactors
	eprintln('picoev_accept_tls_wave: ${wave_conns} TLS keep-alive connections, each handshaken and answered before the next opens, on ${wave_reactors} reactors: ${held} (fair share ${fair}; counted ${spread})')
	for r, n in held {
		assert n <= fair + fair / 2, 'reactor ${r} holds ${n} of ${wave_conns} connections (fair share ${fair}): ${held}'
		assert n >= fair - fair / 2, 'reactor ${r} holds ${n} of ${wave_conns} connections (fair share ${fair}): ${held}'
	}
}

// Lever 7 (cx-platform-net#29, fewer reactors per wave): a TLS client finishes
// its handshake and asks at once, so a wave of short TLS connections (the
// tls-listener-herd row: 1,000 clients, one request each, Connection: close)
// holds most of its connections between the handshake and the answer. The
// spread counted them as held from the end of the handshake, and a member
// more than 3 over the emptiest took no more — so the wave was still dealt
// over every idle member, each one sleeping and waking between nearly every
// event (herd sys time 55.1 us per handshake against Python's 38.3 on box-p,
// net 3d1087ba, box-p-rc11y). A connection not yet answered once is work its
// member is doing now, which the idle signal sees; it is held once answered.
fn test_a_tls_wave_past_its_handshakes_but_not_yet_answered_stays_on_the_reactors_that_keep_up() {
	g, port := wave_group()!
	mut cs := []&net.TcpConn{}
	for _ in 0 .. wave_conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.set_read_timeout(5 * time.second)
		c.write_string('H')! // the handshake is done; the request comes after the wave
		cs << c
		time.sleep(2 * time.millisecond) // one after another, the members idle between them
	}
	time.sleep(100 * time.millisecond)
	dealt := g.live_spread()
	mut held := []int{len: wave_reactors}
	for i, mut c in cs {
		r := finish(mut c, false, '/a${i}')
		assert r >= 0 && r < wave_reactors, 'connection ${i} was not answered'
		held[r]++
	}
	for mut c in cs {
		c.close() or {}
	}
	used := held.filter(it > 0).len
	eprintln('picoev_accept_tls_wave: ${wave_conns} TLS connections past their handshakes, not yet answered, one after another, on ${wave_reactors} idle reactors: dealt ${dealt}; served by ${held}')
	assert sum(dealt) == u64(wave_conns), 'every connection counts as its member\'s: ${dealt}'
	assert used <= 2, 'a wave that idle reactors keep up with was dealt over ${used} of ${wave_reactors}: ${held}'
}

// Lever 8 (cx-platform-net#29, fewer reactors per wave): a short TLS client
// asks with Connection: close, and its connection stays in its member's loop
// after the answer until the client's FIN arrives (the server shuts its side
// for writing after the response: cx_tx_shut_after). Counted as held from the
// answer, a wave of them (the tls-listener-herd row) still put a member more
// than 3 over the emptiest after its first few clients, and the next
// connections went on to the next member: with lever 7 in (net 5501a8d) all 20
// serving threads still did work in a 1,000-client wave on 16 reactors, and the
// server's kernel time read 73.7 us per handshake against Python's 45.1
// (box-2-n29rowsB, box-2-n29prof). A connection answered for the last time brings
// its member no more requests — it is going, not held.
fn test_a_tls_wave_answered_with_connection_close_stays_on_the_reactors_that_keep_up() {
	g, port := wave_group()!
	mut cs := []&net.TcpConn{}
	mut held := []int{len: wave_reactors}
	for i in 0 .. wave_conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.set_read_timeout(5 * time.second)
		c.write_string('HGET /c${i} HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n')!
		mut buf := []u8{len: 4096}
		mut got := ''
		for !got.contains(';') {
			n := c.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			got += buf[..n].bytestr()
		}
		k := got.index('reactor=') or { -1 }
		r := if k < 0 { -1 } else { got[k + 8..].all_before(';').int() }
		assert r >= 0 && r < wave_reactors, 'connection ${i} was not answered'
		held[r]++
		cs << c // the client has its answer and has not closed yet (its FIN is still to come)
		time.sleep(2 * time.millisecond) // one after another, the members idle between them
	}
	spread := g.live_spread()
	for mut c in cs {
		c.close() or {}
	}
	used := held.filter(it > 0).len
	eprintln('picoev_accept_tls_wave: ${wave_conns} TLS connections answered with Connection: close, their clients not yet closed, one after another, on ${wave_reactors} idle reactors: served by ${held} (counted ${spread})')
	assert sum(spread) == u64(wave_conns), 'every connection counts as its member\'s until it goes: ${spread}'
	assert used <= 2, 'a wave of closing connections that idle reactors keep up with was dealt over ${used} of ${wave_reactors}: ${held}'
}

// Lever 12 (cx-platform-net#29, members woken per wave): a burst of TLS
// connections arriving together on a quiet group was dealt to every IDLE
// member (K of a batch each, then the acceptor or the emptiest member), so a
// 1,000-client wave at the default 16 reactors woke all 15 serving members and
// each slept and woke between nearly every handshake step: wave kernel time per
// handshake 64.4 us on 16 reactors, 55.3 on 8 and 32.4 on 4 against Python's
// 57.2 (box-2-n29prof16/17, net 492cbba), herd sys 44.3 vs 39.4 = 1.124. A
// member already running handshakes now takes the next one up to the shake
// depth (what a handshake step costs, against a budget), and an idle member is
// woken only past it — a burst lands on ceil(burst / depth) members. The
// stand-in ClientHello step spins 2 ms here, so a member is busy while the
// burst lands, and CX_HTTP_SHAKE_DEPTH=16 fixes the depth.
fn test_a_tls_burst_arriving_together_wakes_only_the_members_its_depth_needs() {
	unsafe {
		mut st := wave_step_us
		st[0] = 2000 // each ClientHello step busy for 2 ms: a member is not idle while the burst lands
	}
	defer {
		unsafe {
			mut st := wave_step_us
			st[0] = 0
		}
	}
	os.setenv('CX_HTTP_SHAKE_DEPTH', '16', true) // the depth fixed: what is under test is the dealing
	g, port := wave_group()!
	os.unsetenv('CX_HTTP_SHAKE_DEPTH')
	// one handshake first, so the group has measured what a step costs
	mut w := net.dial_tcp('127.0.0.1:${port}')!
	w.set_read_timeout(5 * time.second)
	w.write_string('C')!
	assert finish(mut w, true, '/warm') >= 0, 'the warm-up connection was not answered'
	w.close() or {}
	for _ in 0 .. 50 {
		if sum(g.live_spread()) == 0 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert sum(g.live_spread()) == 0, 'the warm-up connection is gone: ${g.live_spread()}'
	depth := g.shake_depth()
	mut cs := []&net.TcpConn{}
	sw := time.new_stopwatch()
	for _ in 0 .. wave_conns {
		mut c := net.dial_tcp('127.0.0.1:${port}')!
		c.set_read_timeout(5 * time.second)
		c.write_string('C')! // its ClientHello at once, as a TLS client does
		cs << c // together: no pause
	}
	dial_us := sw.elapsed().microseconds()
	time.sleep(200 * time.millisecond)
	dealt := g.live_spread()
	mut held := []int{len: wave_reactors}
	for i, mut c in cs {
		r := finish(mut c, true, '/b${i}')
		assert r >= 0 && r < wave_reactors, 'connection ${i} was not answered'
		held[r]++
	}
	for mut c in cs {
		c.close() or {}
	}
	woken := dealt.filter(it > 0).len
	want := (wave_conns + depth - 1) / depth
	eprintln('picoev_accept_tls_wave: ${wave_conns} TLS connections arriving together on ${wave_reactors} idle reactors (dialled in ${dial_us} us; a 2 ms ClientHello step), shake depth ${depth}: dealt ${dealt} (${woken} members); served by ${held}')
	assert sum(dealt) == u64(wave_conns), 'every connection counts as its member\'s: ${dealt}'
	assert depth == 16, 'CX_HTTP_SHAKE_DEPTH fixes the depth (${depth})'
	assert woken <= want, 'a burst of ${wave_conns} at shake depth ${depth} woke ${woken} members (at most ${want}): ${dealt}'
}
