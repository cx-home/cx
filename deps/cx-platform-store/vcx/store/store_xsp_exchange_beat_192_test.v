module store

import code { caps_set_all, el_attr_str, is_err_value, net_handle_id, net_mut_handle, render_canonical }
import cx
import cxnet
import net
import sync
import time

// cx-platform-store#192 (the second cause, design-store151z 23:25 ET 12-11): a client waiting for
// an answer says nothing. xcl_exchange_payload_ticks / xcl_exchange_frame_ticks (and xcl_stream)
// hold the session's lock from the request to the answer, so the heartbeat thread (xcl_heartbeat)
// cannot write its ping, and the receive loop itself waits on the socket in 1 s idle ticks. A
// daemon that holds the answer past the liveness window then hears nothing from the peer.
// xsp.md §5.1: liveness is 'judged on inbound frames only', and 'a client SHOULD send ping once it
// has been write-idle for half the window (the reference client heartbeats from its receive drain
// loop)'. Every receive loop on an attached session beats.
//
// eb192_stub is that daemon, deterministic, with the §5.1 sweeper's rule and nothing more: it reads
// the client's request, sends `first` (frames on the request's stream), then holds the answer
// `hold_ms`, reading whatever the client writes meanwhile; a peer silent past the 300 ms window is
// DEAD — the stub closes the connection. Otherwise it sends `last` at the end of the hold.
struct Eb192Seen {
mut:
	got   int // bytes the client wrote after its request
	swept i64 // the silence (ms) the stub closed the connection at; 0 = never
}

fn eb192_stub(mut l net.TcpListener, first [][]u8, hold_ms int, last []u8, mut seen Eb192Seen) {
	mut c := l.accept() or { return }
	c.set_read_timeout(10 * time.second)
	mut buf := []u8{len: 4096}
	c.read(mut buf) or { return }
	for b in first {
		c.write(b) or { return }
	}
	c.set_read_timeout(5 * time.millisecond)
	t0 := time.now()
	mut heard := t0
	for time.since(t0).milliseconds() < hold_ms {
		k := c.read(mut buf) or { 0 }
		if k > 0 {
			seen.got += k
			heard = time.now()
		}
		quiet := time.since(heard).milliseconds()
		if quiet > 300 {
			seen.swept = quiet
			c.close() or {}
			return
		}
	}
	c.write(last) or {}
	time.sleep(200 * time.millisecond)
	c.close() or {}
}

fn eb192_session(port int) &XspClientSession {
	caps_set_all()
	conn := cxnet.net_dial_impl('net-dial-tcp', [cx.mk_string('tcp://127.0.0.1:${port}'),
		cx.mk_map([cx.mk_entry('read-deadline', cx.mk_int(i64(xsp_idle_tick_ms)))])])
	assert !is_err_value(conn), 'stub dial: ${render_canonical(conn)}'
	net_id := net_handle_id(conn) or { panic('stub dial: no handle id') }
	mut h := net_mut_handle(conn) or { panic('stub dial: no handle') }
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

fn eb192_listen() (&net.TcpListener, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	return l, port
}

// eb192_payload runs one xcl_exchange_payload_ticks against a stub holding its reply `hold_ms`
fn eb192_payload(hold_ms int) (bool, string, string, Eb192Seen) {
	mut l, port := eb192_listen()
	mut s := eb192_session(port)
	rb := &RemoteBackend{
		xsp: s
	}
	reply := sx_frame_text('reply', s.next_stream + 1, '[ok]', false) or { panic('frame') }
	mut seen := &Eb192Seen{}
	th := spawn eb192_stub(mut l, [][]u8{}, hold_ms, reply, mut seen)
	pv, _, ftype, errn, ok := xcl_exchange_payload_ticks(rb, 'get', '[get "h"]', xcl_reply_ticks)
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	what := if ok { render_canonical(pv) } else { render_canonical(errn) }
	return ok, ftype, what, *seen
}

// eb192_frame is eb192_payload through xcl_exchange_frame_ticks
fn eb192_frame(hold_ms int) (bool, string, string, Eb192Seen) {
	mut l, port := eb192_listen()
	mut s := eb192_session(port)
	rb := &RemoteBackend{
		xsp: s
	}
	reply := sx_frame_text('reply', s.next_stream + 1, '[ok]', false) or { panic('frame') }
	mut seen := &Eb192Seen{}
	th := spawn eb192_stub(mut l, [][]u8{}, hold_ms, reply, mut seen)
	fe, errn, ok := xcl_exchange_frame_ticks(rb, 'ft-search', '[ft-search "fox"]', xcl_reply_ticks)
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	what := if ok { el_attr_str(fe, 'type') } else { render_canonical(errn) }
	return ok, what, what, *seen
}

// eb192_stream is a query stream whose first event comes at once and whose eos the stub holds
fn eb192_stream(hold_ms int) (bool, int, string, Eb192Seen) {
	mut l, port := eb192_listen()
	mut s := eb192_session(port)
	rb := &RemoteBackend{
		xsp: s
	}
	stream := s.next_stream + 1
	ev := sx_frame_text('event', stream, '[hash "h0"]', false) or { panic('frame') }
	eos := sx_frame_text('event', stream, '[eos count=1]', true) or { panic('frame') }
	mut seen := &Eb192Seen{}
	th := spawn eb192_stub(mut l, [ev], hold_ms, eos, mut seen)
	events, errn, ok := xcl_stream(rb, 'query', '[query path="//doc"]')
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	return ok, events.len, render_canonical(errn), *seen
}

fn test_a_reply_held_500_ms_does_not_close_the_session() {
	ok, ftype, what, seen := eb192_payload(500)
	assert seen.swept == 0, 'the daemon held the reply 500 ms and heard nothing from the client for ${seen.swept} ms (window 300 ms): it closed the session (xsp.md §5.1 — the client waiting in xcl_exchange_payload_ticks wrote ${seen.got} bytes; want a ping every half window at most)'
	assert ok && ftype == 'reply', 'the exchange: ok=${ok} type=${ftype} ${what}'
}

fn test_a_frame_reply_held_500_ms_does_not_close_the_session() {
	ok, ftype, what, seen := eb192_frame(500)
	assert seen.swept == 0, 'the daemon held the reply 500 ms and heard nothing from the client for ${seen.swept} ms (window 300 ms): it closed the session (xcl_exchange_frame_ticks wrote ${seen.got} bytes)'
	assert ok && ftype == 'reply', 'the exchange: ok=${ok} ${what}'
}

fn test_a_stream_whose_end_is_held_500_ms_does_not_close_the_session() {
	ok, n, what, seen := eb192_stream(500)
	assert seen.swept == 0, 'the daemon held the stream 500 ms after its first event and heard nothing from the client for ${seen.swept} ms (window 300 ms): it closed the session (xcl_stream wrote ${seen.got} bytes)'
	assert ok && n == 1, 'the stream: ok=${ok} events=${n} ${what}'
}

// the control: an answer inside half the window costs no ping (no beat traffic on a quick answer)
fn test_a_quick_reply_sends_no_ping() {
	ok, ftype, what, seen := eb192_payload(40)
	assert ok && ftype == 'reply', 'the exchange: ok=${ok} type=${ftype} ${what}'
	assert seen.swept == 0 && seen.got == 0, 'a reply 40 ms after the request: the client wrote ${seen.got} bytes (want none)'
}
