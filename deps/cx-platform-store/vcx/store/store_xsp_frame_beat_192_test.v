module store

import code { caps_set_all, el_attr_str, is_err_value, net_handle_id, net_mut_handle, render_canonical }
import cx
import cxnet
import net
import sync
import time

// cx-platform-store#192 (box-p-rs192dn, 9241285e, 12-12, r10 and r18): a client reading a query
// stream stood 262-393 ms inside the read of ONE frame (xsp_read_frame: a part of the frame in its
// buffer, the rest not yet delivered), and wrote no ping meanwhile — its receive loop beats only
// between frames. The daemon heard nothing for a whole 300 ms window and closed the session
// ('connection closed mid-stream'). xsp.md §5.1: liveness is judged on inbound frames only; a
// client that waits for the rest of a frame is write-idle like any other, and pings.
//
// fb192_stub is the daemon with the §5.1 sweeper's rule and nothing more: it reads the request,
// sends `first` (whole frames) and the first half of `last`, holds the second half `hold_ms`,
// reading what the client writes meanwhile; a peer silent past the 300 ms window is DEAD — the
// stub closes the connection. Otherwise it sends the second half at the end of the hold.
struct Fb192Seen {
mut:
	got   int // bytes the client wrote after its request
	swept i64 // the silence (ms) the stub closed the connection at; 0 = never
}

fn fb192_stub(mut l net.TcpListener, first [][]u8, hold_ms int, last []u8, mut seen Fb192Seen) {
	mut c := l.accept() or { return }
	c.set_read_timeout(10 * time.second)
	mut buf := []u8{len: 4096}
	c.read(mut buf) or { return }
	for b in first {
		c.write(b) or { return }
	}
	cut := last.len / 2
	c.write(last[..cut]) or { return }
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
	c.write(last[cut..]) or {}
	time.sleep(200 * time.millisecond)
	c.close() or {}
}

fn fb192_session(port int) &XspClientSession {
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

fn fb192_listen() (&net.TcpListener, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	return l, port
}

// fb192_payload runs one xcl_exchange_payload_ticks against a stub whose reply comes in two halves
fn fb192_payload(hold_ms int) (bool, string, string, Fb192Seen) {
	mut l, port := fb192_listen()
	mut s := fb192_session(port)
	rb := &RemoteBackend{
		xsp: s
	}
	reply := sx_frame_text('reply', s.next_stream + 1, '[ok [note "a reply long enough to be cut in two halves"]]',
		false) or { panic('frame') }
	mut seen := &Fb192Seen{}
	th := spawn fb192_stub(mut l, [][]u8{}, hold_ms, reply, mut seen)
	pv, _, ftype, errn, ok := xcl_exchange_payload_ticks(rb, 'get', '[get "h"]', xcl_reply_ticks)
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	what := if ok { render_canonical(pv) } else { render_canonical(errn) }
	return ok, ftype, what, *seen
}

// fb192_frame is fb192_payload through xcl_exchange_frame_ticks
fn fb192_frame(hold_ms int) (bool, string, Fb192Seen) {
	mut l, port := fb192_listen()
	mut s := fb192_session(port)
	rb := &RemoteBackend{
		xsp: s
	}
	reply := sx_frame_text('reply', s.next_stream + 1, '[ok [note "a reply long enough to be cut in two halves"]]',
		false) or { panic('frame') }
	mut seen := &Fb192Seen{}
	th := spawn fb192_stub(mut l, [][]u8{}, hold_ms, reply, mut seen)
	fe, errn, ok := xcl_exchange_frame_ticks(rb, 'ft-search', '[ft-search "fox"]', xcl_reply_ticks)
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	what := if ok { el_attr_str(fe, 'type') } else { render_canonical(errn) }
	return ok, what, *seen
}

// fb192_stream is a query stream: two events whole, then the third in two halves, then the eos
// with the second half
fn fb192_stream(hold_ms int) (bool, int, string, Fb192Seen) {
	mut l, port := fb192_listen()
	mut s := fb192_session(port)
	rb := &RemoteBackend{
		xsp: s
	}
	stream := s.next_stream + 1
	e0 := sx_frame_text('event', stream, '[hash "h0"]', false) or { panic('frame') }
	e1 := sx_frame_text('event', stream, '[hash "h1"]', false) or { panic('frame') }
	tail := sx_frame_text('event', stream, '[hash "h2" [note "an event long enough to be cut in two"]]',
		false) or { panic('frame') }
	eos := sx_frame_text('event', stream, '[eos count=3]', true) or { panic('frame') }
	// the stub cuts `last` at its middle, which falls inside the third event (it is the longer frame)
	mut last := tail.clone()
	last << eos
	assert last.len / 2 < tail.len
	first := [e0, e1]
	mut seen := &Fb192Seen{}
	th := spawn fb192_stub(mut l, first, hold_ms, last, mut seen)
	events, errn, ok := xcl_stream(rb, 'query', '[query path="//doc"]')
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	return ok, events.len, render_canonical(errn), *seen
}

fn test_a_reply_whose_second_half_comes_500_ms_late_does_not_close_the_session() {
	ok, ftype, what, seen := fb192_payload(500)
	assert seen.swept == 0, 'half a reply, then 500 ms: the daemon heard nothing from the client for ${seen.swept} ms (window 300 ms) and closed the session (xsp.md §5.1 — the client, inside the read of one frame in xcl_exchange_payload_ticks, wrote ${seen.got} bytes; want a ping every half window at most)'
	assert ok && ftype == 'reply', 'the exchange: ok=${ok} type=${ftype} ${what}'
}

fn test_a_frame_reply_whose_second_half_comes_500_ms_late_does_not_close_the_session() {
	ok, what, seen := fb192_frame(500)
	assert seen.swept == 0, 'half a reply, then 500 ms: the daemon heard nothing from the client for ${seen.swept} ms (window 300 ms) and closed the session (xcl_exchange_frame_ticks wrote ${seen.got} bytes)'
	assert ok && what == 'reply', 'the exchange: ok=${ok} ${what}'
}

fn test_a_stream_event_whose_second_half_comes_500_ms_late_does_not_close_the_session() {
	ok, n, what, seen := fb192_stream(500)
	assert seen.swept == 0, 'two events, half of the third, then 500 ms: the daemon heard nothing from the client for ${seen.swept} ms (window 300 ms) and closed the session (xcl_stream wrote ${seen.got} bytes)'
	assert ok && n == 3, 'the stream: ok=${ok} events=${n} ${what}'
}

// the control: halves 40 ms apart cost no ping, and the reply reads whole
fn test_a_reply_in_two_quick_halves_sends_no_ping() {
	ok, ftype, what, seen := fb192_payload(40)
	assert ok && ftype == 'reply', 'the exchange: ok=${ok} type=${ftype} ${what}'
	assert what.contains('cut in two halves'), 'the reply reads whole: ${what}'
	assert seen.swept == 0 && seen.got == 0, 'a reply whose halves came 40 ms apart: the client wrote ${seen.got} bytes (want none)'
}
