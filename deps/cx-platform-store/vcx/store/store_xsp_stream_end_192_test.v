module store

import code { caps_set_all, el_attr_str, is_err_value, net_handle_id, net_mut_handle, render_canonical, xsp_decode_at }
import cx
import cxnet
import net
import sync
import sync.stdatomic
import time

// cx-platform-store#192 (box-p-rs192dn, 9241285e, 12-12, the liveness fn alone: 21 of 27). Two reds,
// one shape: a client reading a long query stream (24,000-32,000 events) stops receiving near its
// end. In a stand it reads nothing more for 30 s (289 pings written, ~12 frames back) while the
// daemon's writer for it waits on an empty queue; in a close its read of one frame takes
// 260-390 ms with the daemon's last write 350 ms back, so it writes no ping and the window lapses.
//
// se192 is that exchange with nothing else in it: the daemon's own writer (sx_conn_writer), queue,
// pacing (sx_pump_stream_locked / sx_conn_wrote through the turn gate) and off-lock pong on one
// side of a loopback connection, the client's own stream loop (xcl_stream) on the other, a 300 ms
// window, and other sessions' turns keeping the gate busy. Every stream must end with all its
// events, and the daemon must never hear nothing from a reading client for a whole window.
struct Se192Seen {
mut:
	stop     u64
	requests u64
	pings    u64
	quiet    u64 // the longest silence (ms) the daemon heard from the client while its stream ran
}

fn se192_session(port int) &XspClientSession {
	caps_set_all()
	conn := cxnet.net_dial_impl('net-dial-tcp', [cx.mk_string('tcp://127.0.0.1:${port}'),
		cx.mk_map([cx.mk_entry('read-deadline', cx.mk_int(i64(xsp_idle_tick_ms)))])])
	assert !is_err_value(conn), 'dial: ${render_canonical(conn)}'
	net_id := net_handle_id(conn) or { panic('dial: no handle id') }
	mut h := net_mut_handle(conn) or { panic('dial: no handle') }
	h.read_deadline_ms = xsp_idle_tick_ms
	return &XspClientSession{
		mu:          sync.new_mutex()
		host:        '127.0.0.1'
		port:        port
		connected:   true
		net_id:      net_id
		handle:      h
		liveness_ms: 300
		last_used:   time.now().unix_milli()
	}
}

fn se192_conn(mine &net.TcpConn, id int) &SxConn {
	now := sx_now_ms()
	mut c := &SxConn{
		id:          id
		open:        true
		established: true
		registered:  true
		last_seen:   now
		heard:       u64(now)
		created:     now - 1000
		out:         sx_out_queue()
	}
	mut h := &code.NetHandle{
		kind:      'socket'
		transport: 'tcp'
		is_open:   true
		conn:      unsafe { mine }
	}
	h.read_deadline_ms = 50
	c.handle = h
	return c
}

// se192_reader is the daemon's reader for the connection: a ping is answered off the lock exactly
// as sx_reader_turn answers it; the request opens a stream of `n` results under a gate turn and
// pushes what the queue takes (the writer resumes the rest as it drains the queue)
fn se192_reader(mut srv StoreXspServer, mut c SxConn, n int, mut seen Se192Seen) {
	for stdatomic.load_u64(&seen.stop) == 0 {
		st, raw := xsp_read_frame(mut c.handle, 16777216)
		if st == .closed {
			return
		}
		if st == .idle {
			continue
		}
		node := xsp_decode_at(raw, 0)
		if !node.is_element() {
			return
		}
		fe := node.element()
		stdatomic.store_u64(&c.heard, u64(sx_now_ms()))
		stream := el_attr_str(fe, 'stream').i64()
		if el_attr_str(fe, 'type') == 'ping' {
			stdatomic.add_u64(&seen.pings, 1)
			if b := sx_pong_bytes(fe, stream) {
				sx_out_push(mut c, b) or {}
			}
			continue
		}
		stdatomic.add_u64(&seen.requests, 1)
		srv.turns.enter()
		srv.mu.lock()
		mut items := []string{cap: n}
		for i in 0 .. n {
			items << '[r h="sha2-256:${i:064}" src="main" [doc id=b-${i} [status held] [title \'quick brown fox ${i}\']]]'
		}
		c.streams[stream] = &SxStream{
			items: items
		}
		sx_pump_stream_locked(mut srv, mut c, stream)
		srv.mu.unlock()
		srv.turns.leave()
	}
}

// se192_watch is the sweeper's eye and nothing more: the longest silence heard from the client
// while a stream of its connection is open or its frames are still queued
fn se192_watch(mut srv StoreXspServer, c &SxConn, mut seen Se192Seen) {
	for stdatomic.load_u64(&seen.stop) == 0 {
		time.sleep(10 * time.millisecond)
		now := sx_now_ms()
		srv.turns.enter()
		srv.mu.lock()
		busy := c.streams.len > 0 || c.out.len > 0
		srv.mu.unlock()
		srv.turns.leave()
		q := now - i64(stdatomic.load_u64(&c.heard))
		if busy && stdatomic.load_u64(&seen.requests) > 0 && q > i64(stdatomic.load_u64(&seen.quiet)) {
			stdatomic.store_u64(&seen.quiet, u64(q))
		}
	}
}

// other sessions' frame turns: `ms` each through the gate, one after the other
fn se192_turns(mut srv StoreXspServer, ms int, stop &u64) {
	for stdatomic.load_u64(stop) == 0 {
		srv.turns.enter()
		srv.mu.lock()
		t0 := time.now()
		for time.since(t0).microseconds() < ms * 1000 {
		}
		srv.mu.unlock()
		srv.turns.leave()
		time.sleep(200 * time.microsecond)
	}
}

struct Se192Out {
	ok     bool
	events int
	what   string
	ms     i64
	quiet  i64
	pings  u64
}

// se192_stream runs one client's query stream of `n` results against the daemon side above
fn se192_stream(mut srv StoreXspServer, id int, n int) Se192Out {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr') }).port() or { panic('port') }
	mut s := se192_session(port)
	mut mine := l.accept() or { panic('accept: ${err}') }
	l.close() or {}
	mut c := se192_conn(mine, id)
	srv.turns.enter()
	srv.mu.lock()
	srv.conns[c.id] = c
	srv.mu.unlock()
	srv.turns.leave()
	mut seen := &Se192Seen{}
	wr := spawn sx_conn_writer(mut srv, mut c)
	rd := spawn se192_reader(mut srv, mut c, n, mut seen)
	wa := spawn se192_watch(mut srv, c, mut seen)
	rb := &RemoteBackend{
		xsp: s
	}
	t0 := sx_now_ms()
	events, errn, ok := xcl_stream(rb, 'query', '[query path="//doc"]')
	ms := sx_now_ms() - t0
	stdatomic.store_u64(&seen.stop, 1)
	wa.wait()
	rd.wait()
	srv.turns.enter()
	srv.mu.lock()
	sx_close_c_locked(mut srv, mut c)
	srv.mu.unlock()
	srv.turns.leave()
	wr.wait()
	s.mu.lock()
	xcl_teardown_locked(mut s)
	s.mu.unlock()
	mine.close() or {}
	return Se192Out{
		ok:     ok
		events: events.len
		what:   render_canonical(errn)
		ms:     ms
		quiet:  i64(stdatomic.load_u64(&seen.quiet))
		pings:  stdatomic.load_u64(&seen.pings)
	}
}

fn se192_round(mut srv StoreXspServer, round int, clients int, n int) []Se192Out {
	mut ths := []thread Se192Out{}
	for k in 0 .. clients {
		ths << spawn se192_stream(mut srv, round * 100 + k + 1, n)
	}
	mut outs := []Se192Out{}
	for t in ths {
		outs << t.wait()
	}
	return outs
}

fn se192_server() &StoreXspServer {
	return &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			liveness_ms:     300
			handshake_ms:    30000
			max_frame_bytes: 16777216
		}
	}
}

fn test_a_long_stream_ends_with_all_its_events_and_the_client_never_falls_silent() {
	mut srv := se192_server()
	stop := u64(0)
	mut load := []thread{}
	for _ in 0 .. 2 {
		load << spawn se192_turns(mut srv, 2, &stop)
	}
	n := 30000
	mut bad := []string{}
	mut worst_quiet := i64(0)
	mut worst_ms := i64(0)
	for round in 0 .. 12 {
		for k, o in se192_round(mut srv, round, 3, n) {
			if o.quiet > worst_quiet {
				worst_quiet = o.quiet
			}
			if o.ms > worst_ms {
				worst_ms = o.ms
			}
			if !o.ok || o.events != n || o.quiet >= 300 {
				bad << 'round ${round} client ${k}: ok=${o.ok} ${o.events} of ${n} events in ${o.ms} ms, the daemon heard nothing for ${o.quiet} ms at most (${o.pings} pings) ${o.what}'
			}
		}
		if bad.len > 0 {
			break
		}
	}
	stdatomic.store_u64(&stop, 1)
	for t in load {
		t.wait()
	}
	println('se192: 36 streams of ${n} events: the slowest ${worst_ms} ms, the longest silence heard ${worst_quiet} ms')
	assert bad.len == 0, 'a stream of ${n} events over loopback, window 300 ms: ${bad.join(' | ')}'
}
