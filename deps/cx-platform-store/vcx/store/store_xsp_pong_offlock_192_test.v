module store

import code { el_attr_str, xsp_decode_at }
import net
import sync
import sync.stdatomic
import time

// cx-platform-store#192 (trace 8c554bcf, box-p 12-12, the liveness fn alone r9): a slow client's
// query stream stopped 30 s short of its end (29,775 events read, then none; 286 pings written,
// 12 pongs back) while the sweeper waited 5-7 s for srv.mu. Every ping is a reader turn: the
// turn gate, then srv.mu — and with every waiting client now beating (23e773d9), those turns keep
// srv.mu busy, and the paced stream's writer (sx_conn_wrote) and the sweeper, which take srv.mu
// outside the gate, wait behind them. A ping asks nothing of the store: the reader answers it
// with its pong off the gate and off srv.mu (xsp.md §5.1: the receiver MUST answer pong, echoing
// the stream-id and payload).
//
// po192: a registered, established connection over a socket pair; the test holds srv.mu (a long
// turn of another session's) while the connection's reader takes in a ping.
fn po192_pair() (&net.TcpConn, &net.TcpConn) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr: ${err}') }).port() or { panic('port: ${err}') }
	mut peer := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	mut mine := l.accept() or { panic('accept: ${err}') }
	l.close() or {}
	return peer, mine
}

fn po192_conn(mine &net.TcpConn) &SxConn {
	now := time.now().unix_milli()
	mut c := &SxConn{
		id:          7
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
	h.read_deadline_ms = xsp_idle_tick_ms
	c.handle = h
	return c
}

fn po192_turn(mut srv StoreXspServer, mut c SxConn, done &u64) {
	sx_reader_turn(mut srv, mut c)
	stdatomic.store_u64(done, 1)
}

fn test_a_ping_is_answered_while_another_turn_holds_the_lock() {
	mut peer, mut mine := po192_pair()
	defer {
		peer.close() or {}
		mine.close() or {}
	}
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			liveness_ms:     300
			handshake_ms:    30000
			max_frame_bytes: 16777216
		}
	}
	mut c := po192_conn(mine)
	srv.conns[c.id] = c
	b := sx_frame_text('ping', 41, 'beat', false) or { panic('frame') }
	peer.write(b) or { panic('write: ${err}') }
	srv.mu.lock() // another session's long turn
	done := u64(0)
	th := spawn po192_turn(mut srv, mut c, &done)
	t0 := time.now()
	for time.since(t0).milliseconds() < 200 && c.out.len == 0 {
		time.sleep(2 * time.millisecond)
	}
	queued := c.out.len
	answered := stdatomic.load_u64(&done)
	srv.mu.unlock()
	th.wait()
	assert queued == 1, 'a ping that arrived while another turn held srv.mu for 200 ms: ${queued} pong(s) queued (want 1 — the reader answers a ping without srv.mu; behind the lock, beating clients starve the paced stream writer and the sweeper)'
	assert answered == 1, 'the reader\'s turn on the ping ended while srv.mu was held'
	mut got := []u8{}
	assert sx_out_try_pop(c, mut got), 'the pong is in the outbound queue'
	node := xsp_decode_at(got, 0)
	assert node.is_element(), 'the pong decodes'
	fe := node.element()
	assert el_attr_str(fe, 'type') == 'pong' && el_attr_str(fe, 'stream') == '41', 'pong on the ping\'s stream: ${el_attr_str(fe, 'type')} ${el_attr_str(fe, 'stream')}'
}

// the control: a verb still takes its turn under srv.mu (only the ping is answered off the lock)
fn test_a_request_still_waits_for_the_lock() {
	mut peer, mut mine := po192_pair()
	defer {
		peer.close() or {}
		mine.close() or {}
	}
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			liveness_ms:     300
			handshake_ms:    30000
			max_frame_bytes: 16777216
		}
	}
	mut c := po192_conn(mine)
	srv.conns[c.id] = c
	b := sx_frame_text('request', 43, '[session]', false) or { panic('frame') }
	peer.write(b) or { panic('write: ${err}') }
	srv.mu.lock()
	done := u64(0)
	th := spawn po192_turn(mut srv, mut c, &done)
	time.sleep(150 * time.millisecond)
	waited := stdatomic.load_u64(&done) == 0 && stdatomic.load_u64(&c.holding) == 1
	c.open = false // the turn then ends at the lock without dispatching on this bare server
	srv.mu.unlock()
	th.wait()
	assert waited, 'a request waits for srv.mu, its frame held (holding=1) — the store\'s state is the lock\'s'
}
