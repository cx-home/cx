module store

import code { caps_set_all, is_err_value, net_h_write, net_mut_handle, render_canonical, xsp_text_frame_bytes }
import cx
import cxnet
import net
import sync
import time

// cx-platform-store#192 (judged by design-store151aa 04:39 ET 12-12, item 2): the peer revocation
// feed (sx_peer_feed_consume, store_xsp_peer.v) is a client receive loop too: subscribed, it waits
// for [revoke] events and writes nothing, and a peer daemon with a liveness window judges it on
// inbound frames only (xsp.md §5.1). The stub peer answers the feed-sub (and a [session] ask with
// its window: 300 ms, 3 s for the 40 ms control), then stays quiet `hold_ms`, reading what the feed client writes; a client
// silent past the window is DEAD — the stub closes. Else it closes at the end of the hold.
struct Pr192Seen {
mut:
	got       int // bytes the client wrote after its request
	swept     i64 // the silence (ms) the stub closed the connection at; 0 = never
	closed_at i64 // sx_now_ms() when the stub closed at the end of its hold; 0 = never
}

fn pr192_listen() (&net.TcpListener, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	return l, port
}

fn pr192_stub(mut l net.TcpListener, hold_ms int, window_ms int, mut seen Pr192Seen) {
	mut c := l.accept() or { return }
	c.set_read_timeout(10 * time.second)
	mut buf := []u8{len: 4096}
	// the feed-sub and the [session] ask come in two writes: take both whole before the
	// replies, however late the second one comes (cx-platform-store#205: a loaded box wrote
	// the ask past a 30 ms read, and its bytes were counted as written after the asks)
	fsub := cx.parse('[feed [planes "revocations"]]') or { return }
	sess := cx.parse('[session]') or { return }
	fa := xsp_text_frame_bytes('request', 1, fsub.elements[0]) or { return }
	sa := xsp_text_frame_bytes('request', 2, sess.elements[0]) or { return }
	asks := fa.len + sa.len
	// (the client writes nothing else before the replies: its beat needs the window)
	mut took := 0
	for took < asks {
		took += c.read(mut buf) or { return }
	}
	sub := sx_frame_text('reply', 1, '[feed-sub]', false) or { return }
	lim := sx_frame_text('reply', 2, '[session liveness-ms=${window_ms}]', false) or { return }
	c.write(sub) or { return }
	c.write(lim) or { return }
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
		if quiet > window_ms {
			seen.swept = quiet
			c.close() or {}
			return
		}
	}
	seen.closed_at = sx_now_ms()
	c.close() or {}
}

// pr192_feed — subscribed, what the stub saw, and sx_now_ms() just before the feed client
// started (its [session] ask, and so the first beat's clock, are no earlier)
fn pr192_feed(hold_ms int, window_ms int) (bool, Pr192Seen, i64) {
	caps_set_all()
	mut l, port := pr192_listen()
	mut seen := &Pr192Seen{}
	th := spawn pr192_stub(mut l, hold_ms, window_ms, mut seen)
	conn := cxnet.net_dial_impl('net-dial-tcp', [cx.mk_string('tcp://127.0.0.1:${port}'),
		cx.mk_map([cx.mk_entry('read-deadline', cx.mk_int(i64(xsp_handshake_budget_ms)))])])
	assert !is_err_value(conn), 'stub dial: ${render_canonical(conn)}'
	mut h := net_mut_handle(conn) or { panic('stub dial: no handle') }
	h.read_deadline_ms = xsp_handshake_budget_ms
	// the feed-sub went out as sx_peer_session sends it
	sub := cx.parse('[feed [planes "revocations"]]') or { panic('parse') }
	req := xsp_text_frame_bytes('request', 1, sub.elements[0]) or { panic('frame') }
	net_h_write(mut h, req) or { panic('write: ${err}') }
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			max_frame_bytes: 16777216
		}
	}
	called := sx_now_ms()
	subscribed, _ := sx_peer_feed_consume(mut srv, mut h, 0)
	th.wait()
	l.close() or {}
	return subscribed, *seen, called
}

fn test_a_peer_feed_quiet_500_ms_is_not_closed_as_silent() {
	subscribed, seen, _ := pr192_feed(500, 300)
	assert subscribed, 'the feed-sub reply was not taken'
	assert seen.swept == 0, 'the peer daemon had no event for the feed 500 ms and heard nothing from the feed client for ${seen.swept} ms (window 300 ms): it closed the feed (sx_peer_feed_consume wrote ${seen.got} bytes after its asks)'
}

// the control: a feed the peer closes after 40 ms costs no ping. The peer's window is 3 s
// here, so the first beat is due a third of it (1 s) after the client's [session] ask, and
// that ask is no earlier than `called`: a run whose close came within 1 s of `called` closed
// before any beat was due, and every byte the stub read after the asks is a defect.
// cx-platform-store#205: under the 300 ms window (beat at 100 ms) a loaded box ended the
// stub's 40 ms past the beat (21 bytes at load1 8-12; on E-cores alone, taskpolicy -b, the
// closes came 150-200 ms after the start). A run past 1 s proves nothing either way, and
// the test takes another, up to 5.
fn test_a_peer_feed_closed_after_40_ms_sends_no_ping() {
	mut late := []i64{}
	for _ in 0 .. 5 {
		subscribed, seen, called := pr192_feed(40, 3000)
		assert subscribed && seen.swept == 0, 'subscribed=${subscribed} swept=${seen.swept}'
		assert seen.closed_at > 0, 'the stub did not close at the end of its 40 ms hold'
		took := seen.closed_at - called
		if took >= 1000 {
			late << took
			continue
		}
		assert seen.got == 0, '40 ms (closed ${took} ms after the client started, before its first beat was due at 1,000 ms): the feed client wrote ${seen.got} bytes after its asks (want none)'
		return
	}
	assert false, 'no run of 5 closed within 1,000 ms of the feed client starting (closes at ${late} ms): the box is too loaded to read the control'
}
