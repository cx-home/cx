module store

import code
import net
import os
import sync
import sync.stdatomic
import time

// cx-platform-store#55: the liveness sweeper closes only a peer that is silent. Two connections
// it closed on reference#22's 1,000,000-document run on the combined build (store 3a2af62, m7:
// rc 0, every row, four 'missed the liveness window' lines in serve.log) were not silent peers:
//   - a connection whose reader holds a frame: the frame arrived (`heard`), and the reader waits
//     for srv.mu behind a run of long turns — the load's 10,000-document docs-put batches hold
//     the lock 12-40 s each, the path and geo verbs 25-30 s — so the frame can wait longer than
//     the 30 s window, and the sweeper, taking the lock between two turns, closed the session
//     with its request in hand (the issue's first bullet, past one window's wait);
//   - a connection whose reader has seen the peer hang up and waits for srv.mu to close it: the
//     peer closed, it did not miss the window, and the sweeper's line called it a liveness miss.
// The sweeper's test is sx_conn_silent; the reader marks `holding` and `gone` without the lock.

fn lh_conn(silent_ms i64, now i64) &SxConn {
	return &SxConn{
		id:          7
		open:        true
		established: true
		last_seen:   now - silent_ms
		heard:       u64(now - silent_ms)
		created:     now - silent_ms - 1000
	}
}

fn test_a_silent_peer_misses_the_window() {
	now := time.now().unix_milli()
	c := lh_conn(45000, now)
	assert sx_conn_silent(c, now, 30000), 'a peer that sent nothing for 45 s is past a 30 s window'
	d := lh_conn(5000, now)
	assert !sx_conn_silent(d, now, 30000), 'a peer heard 5 s ago is inside a 30 s window'
}

fn test_a_frame_the_reader_holds_is_not_silence() {
	now := time.now().unix_milli()
	mut c := lh_conn(45000, now)
	stdatomic.store_u64(&c.holding, 1)
	assert !sx_conn_silent(c, now, 30000), 'the reader took a frame in 45 s ago and still holds it (waiting for srv.mu behind long turns): the peer is not silent, the daemon is'
	stdatomic.store_u64(&c.holding, 0)
	assert sx_conn_silent(c, now, 30000), 'once the frame is served the window runs from the turn'
}

fn test_a_peer_that_hung_up_is_not_a_liveness_miss() {
	now := time.now().unix_milli()
	mut c := lh_conn(45000, now)
	stdatomic.store_u64(&c.gone, 1)
	assert !sx_conn_silent(c, now, 30000), 'the reader saw the peer close and closes the connection itself: no liveness close'
}

// cx-platform-store#26 (store_remote_umbrella_test's liveness case, p26g): an object-graph
// write (objects-put, refs-set) is served on a thread of its own, off srv.mu
// (sx_graph_write): the reader's turn ends at the spawn, and the write then waits for the
// store's lock — behind another session's put-docs commit and its level merges — and for the
// group commit's flush. The peer waits for the answer all that time; it is the daemon's work,
// not the peer's silence (xsp.md §5.1). A writer was closed 'silent 636 ms, window 300 ms'
// with its objects-put in the daemon's hands.
fn test_a_graph_write_the_daemon_serves_off_the_lock_is_not_silence() {
	now := time.now().unix_milli()
	mut c := lh_conn(45000, now)
	sx_conn_graph_begin(mut c)
	assert !sx_conn_silent(c, now, 30000), 'the daemon holds the peer\'s objects-put (waiting for the store lock or the flush): the peer is not silent'
	sx_conn_graph_begin(mut c)
	sx_conn_graph_end(mut c, now)
	assert !sx_conn_silent(c, now, 30000), 'one of two graph writes answered: the other is still the daemon\'s'
	sx_conn_graph_end(mut c, now)
	assert !sx_conn_silent(c, now + 1000, 30000), 'the window runs again from the answer'
	assert sx_conn_silent(c, now + 45000, 30000), 'and a peer silent past the window after its answer misses it'
}

// cx-private#2070 (box-1 p2oc, store_remote_umbrella_test's liveness case under load): a reader
// with no frame for a second takes srv.mu at its idle tick to ask whether its connection is still
// open. Behind a long turn (a 4,000-document put-docs) it waits there, and the peer's next frame
// sits unread in the socket: `heard` cannot move. The writer's aliases-set came just after its
// objects-put was answered; the sweeper took the lock first and closed it 'silent 1206 ms,
// window 300 ms'. That wait is the daemon's lock, not the peer's silence (xsp.md §5.1).
fn lh_server() &StoreXspServer {
	return &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			liveness_ms:  300
			handshake_ms: 30000
		}
	}
}

fn lh_idle(mut srv StoreXspServer, mut c SxConn) bool {
	return sx_reader_idle(mut srv, mut c)
}

fn test_the_idle_ticks_wait_for_the_lock_is_not_silence() {
	mut srv := lh_server()
	t0 := time.now().unix_milli()
	mut c := lh_conn(100, t0) // heard 100 ms ago: inside a 300 ms window
	srv.conns[c.id] = c
	srv.mu.lock() // a long turn holds the daemon's lock
	th := spawn lh_idle(mut srv, mut c)
	time.sleep(700 * time.millisecond)
	assert !sx_conn_silent(c, time.now().unix_milli(), 300), 'the reader waits for srv.mu at its idle tick and cannot read the peer\'s frame: the daemon\'s lock, not the peer\'s silence'
	srv.mu.unlock()
	assert th.wait(), 'the connection is open'
	srv.mu.lock() // the sweeper's next look, under the lock
	silent := sx_conn_silent(c, time.now().unix_milli(), 300)
	srv.mu.unlock()
	assert !silent, 'once the reader has the lock the window resumes with the 100 ms it had heard before the wait — not 800 ms'
}

fn test_a_silent_peer_still_misses_the_window_after_an_idle_ticks_wait() {
	mut srv := lh_server()
	t0 := time.now().unix_milli()
	mut c := lh_conn(45000, t0) // silent 45 s before the tick
	srv.conns[c.id] = c
	srv.mu.lock()
	th := spawn lh_idle(mut srv, mut c)
	time.sleep(200 * time.millisecond)
	srv.mu.unlock()
	assert th.wait()
	assert sx_conn_silent(c, time.now().unix_milli(), 30000), 'the silence the peer had before the wait still counts: 45 s is past a 30 s window'
	mut d := lh_conn(29900, time.now().unix_milli())
	assert lh_idle(mut srv, mut d)
	assert sx_conn_silent(d, time.now().unix_milli() + 200, 30000), 'an idle tick with no wait for the lock gives a silent peer nothing'
}

// the bulk docs-put's held answer (cx-platform-store#58): the reader runs the collection, then
// waits for srv.mu to send it — the peer waits for that answer, so the wait is not its silence
fn lh_release(mut srv StoreXspServer, mut c SxConn) bool {
	sx_reader_release(mut srv, mut c)
	return true
}

fn test_a_held_bulk_answers_wait_for_the_lock_is_not_silence() {
	mut srv := lh_server()
	t0 := time.now().unix_milli()
	mut c := lh_conn(100, t0)
	c.out = sx_out_queue()
	srv.conns[c.id] = c
	c.release_reply = [u8(1), 2, 3]
	c.release_n = 1
	srv.mu.lock()
	th := spawn lh_release(mut srv, mut c)
	time.sleep(700 * time.millisecond)
	assert !sx_conn_silent(c, time.now().unix_milli(), 300), 'the daemon holds the peer\'s docs-put answer and waits for srv.mu to send it: not the peer\'s silence'
	srv.mu.unlock()
	assert th.wait()
	srv.mu.lock()
	silent := sx_conn_silent(c, time.now().unix_milli(), 300)
	srv.mu.unlock()
	assert !silent, 'the window runs again from the moment the answer is sent'
}

// cx-platform-store#139 (DESIGN-139b cause B): a frame that has ARRIVED is not silence, even when
// no reader has taken it in yet. On box-2 under suite load (sound-store139d run 1) a heartbeating
// holder was swept 'silent 511 ms, window 300 ms' as two other holders' 20,000-document turns
// ended in their bulk collections: a stop-the-world collection freezes every reader, the peer's
// pings wait unread in the socket and `heard` cannot move, and the sweeper — which can run before
// that reader once the threads resume — read the daemon's own pause as the peer's silence. Here
// no reader runs at all: the peer's ping sits in the daemon side's socket, as it does then.
fn lh_socket_pair() (&net.TcpConn, &net.TcpConn) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr: ${err}') }).port() or { panic('port: ${err}') }
	mut peer := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	mut mine := l.accept() or { panic('accept: ${err}') }
	l.close() or {}
	return peer, mine
}

fn lh_socket_conn(mine &net.TcpConn, silent_ms i64, now i64) &SxConn {
	mut c := lh_conn(silent_ms, now)
	c.handle = &code.NetHandle{
		kind:      'socket'
		transport: 'tcp'
		is_open:   true
		conn:      unsafe { mine }
	}
	return c
}

fn lh_wait_readable(mine &net.TcpConn) {
	for _ in 0 .. 100 {
		if os.fd_is_pending(mine.sock.handle) {
			return
		}
		time.sleep(10 * time.millisecond)
	}
}

fn test_a_frame_waiting_unread_in_the_socket_is_not_silence() {
	mut peer, mut mine := lh_socket_pair()
	defer {
		peer.close() or {}
		mine.close() or {}
	}
	now := time.now().unix_milli()
	c := lh_socket_conn(mine, 800, now) // last heard 800 ms ago: past a 300 ms window
	assert sx_conn_silent(c, now, 300), 'control: nothing sent and nothing unread — a peer silent 800 ms misses a 300 ms window'
	b := sx_frame_text('ping', 9, 'beat', false) or { panic('frame') }
	peer.write(b) or { panic('write: ${err}') }
	lh_wait_readable(mine)
	assert !sx_conn_silent(c, time.now().unix_milli(), 300), 'the peer\'s ping has arrived and waits unread in the socket (the daemon\'s readers frozen by a collection): the peer is not silent, the daemon is'
}

fn test_a_peer_whose_bytes_were_taken_in_is_silent_again() {
	mut peer, mut mine := lh_socket_pair()
	defer {
		peer.close() or {}
		mine.close() or {}
	}
	b := sx_frame_text('ping', 9, 'beat', false) or { panic('frame') }
	// half a frame, taken in by the reader: a peer that stops mid-frame has nothing unread
	peer.write(b[..b.len / 2]) or { panic('write: ${err}') }
	lh_wait_readable(mine)
	mut buf := []u8{len: 64}
	mine.read(mut buf) or { panic('read: ${err}') }
	now := time.now().unix_milli()
	c := lh_socket_conn(mine, 800, now)
	assert sx_conn_silent(c, now, 300), 'the reader took the bytes in and the peer sent nothing since: still past the window'
}

// cx-platform-store#192 (store_remote_umbrella_test's liveness case alone on box-p, 1 of 8 red: a
// slow client's store:query! 'connection closed mid-stream', the daemon 'missed the liveness
// window (silent 338-712 ms, window 300 ms)'): a query's answer is pushed into the connection's
// outbound queue until the queue is near full, and the stream waits ('paced'); the writer, once it
// has drained the queue to half, takes srv.mu to push the stream again (sx_conn_wrote). Behind
// another session's turn (a 4,000-document put-docs) it waits there — and while it waits it writes
// none of the frames still queued, so `fed` cannot move, and the peer, reading an unbounded stream
// (its heartbeat waits on its session lock while the stream is read), sends nothing. The daemon
// holds the peer's answer and waits for its own lock: not the peer's silence (xsp.md §5.1).
fn lh_wrote(mut srv StoreXspServer, mut c SxConn) bool {
	sx_conn_wrote(mut srv, mut c)
	return true
}

fn test_a_paced_streams_wait_for_the_lock_is_not_silence() {
	mut srv := lh_server()
	t0 := time.now().unix_milli()
	mut c := lh_conn(100, t0) // the writer delivered a frame 100 ms ago: inside a 300 ms window
	c.out = sx_out_queue()
	srv.conns[c.id] = c
	stdatomic.store_u64(&c.paced, 1) // a stream waits for room; the queue has drained to half
	srv.mu.lock() // another session's long turn holds the daemon's lock
	th := spawn lh_wrote(mut srv, mut c)
	time.sleep(700 * time.millisecond)
	assert !sx_conn_silent(c, time.now().unix_milli(), 300), 'the writer waits for srv.mu to push the peer\'s paced answer: the daemon\'s lock, not the peer\'s silence'
	srv.mu.unlock()
	assert th.wait()
	srv.mu.lock() // the sweeper's next look, under the lock
	silent := sx_conn_silent(c, time.now().unix_milli(), 300)
	srv.mu.unlock()
	assert !silent, 'once the writer has the lock the window resumes with the 100 ms it had before the wait — not 800 ms'
}

fn test_a_silent_peer_still_misses_the_window_after_a_paced_streams_wait() {
	mut srv := lh_server()
	t0 := time.now().unix_milli()
	mut c := lh_conn(45000, t0) // silent 45 s before the writer's wait
	c.out = sx_out_queue()
	srv.conns[c.id] = c
	stdatomic.store_u64(&c.paced, 1)
	srv.mu.lock()
	th := spawn lh_wrote(mut srv, mut c)
	time.sleep(200 * time.millisecond)
	srv.mu.unlock()
	assert th.wait()
	assert sx_conn_silent(c, time.now().unix_milli(), 30000), 'the silence the peer had before the wait still counts: 45 s is past a 30 s window'
}
