module store

import sync
import sync.stdatomic
import time

// cx-platform-store#192 (box-p-rs192bk, 851a2089, 12-12, the liveness fn alone r7/r11/r14): a slow
// client's query stream stopped 30 s short of its end (28,272 events read, then none; 287 pings
// written, 11 frames of other streams back; 0 bytes buffered) while the sweeper waited 7.4 s for
// srv.mu. The pings are answered off the lock (4a748dca), so the pongs that did not come back
// were queued behind the connection's writer: it stood in sx_conn_wrote, waiting for srv.mu to
// resume the paced stream. Frame turns reach srv.mu through the arrival-order gate, whose next
// ticket polls and takes the lock the moment the turn before it leaves; srv.mu is first-fit, so a
// writer that waits on the lock outside the gate is woken at each unlock and loses the race to
// that ticket, turn after turn, for as long as turns keep coming.
//
// wg192: a paced connection's writer resumes while four sessions keep the gate busy with 2 ms
// turns (the gate always holding a next ticket). box-1 probe (12-12) of the writer outside the gate:
// with 2, 4 or 8 sessions of 2 ms turns it was not resumed within 2 s; of 0.2 ms turns, up to
// 719 ms; through the gate, at most 32 ms in every shape.
struct Wg192Load {
mut:
	stop  u64
	turns u64
}

fn wg192_turns(mut srv StoreXspServer, mut l Wg192Load) {
	for stdatomic.load_u64(&l.stop) == 0 {
		srv.turns.enter()
		srv.mu.lock()
		t0 := time.now()
		for time.since(t0).microseconds() < 2000 {
		}
		stdatomic.add_u64(&l.turns, 1)
		srv.mu.unlock()
		srv.turns.leave()
	}
}

fn wg192_wrote(mut srv StoreXspServer, mut c SxConn, done &u64) {
	sx_conn_wrote(mut srv, mut c)
	stdatomic.store_u64(done, u64(sx_now_ms()))
}

fn wg192_server() &StoreXspServer {
	return &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			liveness_ms:     300
			handshake_ms:    30000
			max_frame_bytes: 16777216
		}
	}
}

fn wg192_conn() &SxConn {
	now := sx_now_ms()
	return &SxConn{
		id:          9
		open:        true
		established: true
		registered:  true
		last_seen:   now
		heard:       u64(now)
		created:     now - 1000
		out:         sx_out_queue()
		paced:       1 // a paced stream waits; the queue has drained below half (empty)
	}
}

fn test_a_paced_writer_resumes_while_frame_turns_keep_coming() {
	mut srv := wg192_server()
	mut c := wg192_conn()
	srv.conns[c.id] = c
	mut l := &Wg192Load{}
	mut load := []thread{}
	for _ in 0 .. 4 {
		load << spawn wg192_turns(mut srv, mut l)
	}
	time.sleep(50 * time.millisecond) // the gate is busy: every turn has a next ticket behind it
	mut worst := i64(0)
	mut resumed := u64(1)
	for _ in 0 .. 5 {
		stdatomic.store_u64(&c.paced, 1)
		done := u64(0)
		t0 := sx_now_ms()
		th := spawn wg192_wrote(mut srv, mut c, &done)
		for sx_now_ms() - t0 < 2000 && stdatomic.load_u64(&done) == 0 {
			time.sleep(1 * time.millisecond)
		}
		d := stdatomic.load_u64(&done)
		if d == 0 {
			resumed = 0
			stdatomic.store_u64(&l.stop, 1) // starved: stop the turns so the writer can finish
			th.wait()
			break
		}
		th.wait()
		if i64(d) - t0 > worst {
			worst = i64(d) - t0
		}
		time.sleep(20 * time.millisecond)
	}
	turns := stdatomic.load_u64(&l.turns)
	stdatomic.store_u64(&l.stop, 1)
	for t in load {
		t.wait()
	}
	waited := if resumed == 0 { i64(-1) } else { worst }
	assert resumed != 0 && waited < 250, 'the paced writer\'s worst of 5 resumes took ${waited} ms (-1 = one not within 2 s) while four sessions took ${turns} turns of 2 ms through the gate (want < 250 ms: a writer that waits on srv.mu outside the gate loses every unlock to the next ticket, and the stream and every pong queued behind it stand still)'
	assert stdatomic.load_u64(&c.paced) == 0, 'the writer cleared the paced mark under the lock'
	assert stdatomic.load_u64(&c.wwait) == 0, 'the writer no longer holds the connection'
}

// the control: with no frame turns the writer resumes at once, and a writer with no paced
// stream does not wait for srv.mu at all (it returns while another turn holds the lock)
fn test_an_unpaced_writer_never_waits_for_the_lock() {
	mut srv := wg192_server()
	mut c := wg192_conn()
	srv.conns[c.id] = c
	t0 := sx_now_ms()
	sx_conn_wrote(mut srv, mut c)
	assert sx_now_ms() - t0 < 100, 'an idle server: the paced writer resumed in ${sx_now_ms() - t0} ms'
	assert stdatomic.load_u64(&c.paced) == 0
	srv.mu.lock() // another session's long turn
	done := u64(0)
	th := spawn wg192_wrote(mut srv, mut c, &done)
	t1 := sx_now_ms()
	for sx_now_ms() - t1 < 200 && stdatomic.load_u64(&done) == 0 {
		time.sleep(2 * time.millisecond)
	}
	returned := stdatomic.load_u64(&done) != 0
	srv.mu.unlock()
	th.wait()
	assert returned, 'a writer with no paced stream returned while srv.mu was held'
}
