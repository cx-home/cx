module store

import code { caps_set_all, is_err_value, net_h_write, net_handle_id, net_mut_handle, render_canonical }
import cx
import cxnet
import net
import sync
import time

// cx-platform-store#192: the pipelined journal pages' collect loop (xcl_pipe_collect_locked,
// cx-platform-store#175) is a receive loop that holds s.mu like an exchange: while the daemon holds
// the answer of a pipelined page past the liveness window, the client must beat (xsp.md §5.1).
// The stub daemon is pb192_stub, a copy of pb192_stub (store_xsp_exchange_beat_192_test.v): a V
// test file compiles alone, so each carries its own.
struct Pb192Seen {
mut:
	got   int // bytes the client wrote after its request
	swept i64 // the silence (ms) the stub closed the connection at; 0 = never
}

fn pb192_stub(mut l net.TcpListener, first [][]u8, hold_ms int, last []u8, mut seen Pb192Seen) {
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

fn pb192_session(port int) &XspClientSession {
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

fn pb192_listen() (&net.TcpListener, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	return l, port
}

fn pb192_collect(hold_ms int) (int, int, Pb192Seen) {
	mut l, port := pb192_listen()
	mut s := pb192_session(port)
	stream := s.next_stream + 1
	reply := sx_frame_text('reply', stream, '[ok]', false) or { panic('frame') }
	mut seen := &Pb192Seen{}
	th := spawn pb192_stub(mut l, [][]u8{}, hold_ms, reply, mut seen)
	// the page itself went out before the collect (the stub reads it as the request)
	page := sx_frame_text('request', stream, '[journal-append-all]', false) or { panic('frame') }
	net_h_write(mut s.handle, page) or { panic('write: ${err}') }
	s.mu.lock()
	s.pipe << stream
	xcl_pipe_collect_locked(mut s, 0)
	left := s.pipe.len
	errs := s.pipe_errs.len
	s.mu.unlock()
	th.wait()
	l.close() or {}
	xcl_teardown_locked(mut s)
	return left, errs, *seen
}

fn test_a_pipelined_page_answer_held_500_ms_does_not_close_the_session() {
	left, errs, seen := pb192_collect(500)
	assert seen.swept == 0, 'the daemon held a pipelined page answer 500 ms and heard nothing from the client for ${seen.swept} ms (window 300 ms): it closed the session (xcl_pipe_collect_locked wrote ${seen.got} bytes)'
	assert left == 0 && errs == 0, 'the collect: ${left} pages unanswered, ${errs} errs'
}
