module fabric

import code { NetHandle, xsp_frame_octets }
import net
import store
import time

// cx-platform-fabric#11 (the fan-out rows' p99: 0.18 ms at 10 subscribers and
// 1.12 at 100 against NATS core's 0.17 and 0.59, box-p r3x). The slow events
// of a row are one window some 10 to 20 ms after its first event, in which
// the daemon's fan-out burns 1.7 times the CPU time an event (wall = thread
// CPU: it is never off its core) and the client's receipts come three times
// as far apart. It is there with the collector held off in both processes
// and at any scheduling tier, and it is gone when one busy thread runs
// beside the row (box-p a1 - a4): a paced flow leaves every thread parked
// between events — the publisher's reader in its read, the subscribers'
// readers in theirs — and the box lowers the cores' performance state under
// a row that looks idle. NATS core's runtime keeps a thread looking for work.
// A connection's reader whose frames come as a paced flow (the one before
// under fs_reader_flow_ns ago) looks at its socket without parking for up to
// fs_reader_spin_ns before it parks in its read; an idle connection, a TLS
// or unix one, and a reader between a burst's buffered frames never do.

struct RsSide {
mut:
	client &net.TcpConn
	c      &FsConn
}

fn rs_side(deadline_ms int) RsSide {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	return RsSide{
		client: client
		c:      &FsConn{
			id:     1
			open:   true
			handle: &NetHandle{
				kind:             'socket'
				transport:        'tcp'
				is_open:          true
				conn:             side
				read_deadline_ms: deadline_ms
			}
		}
	}
}

fn rs_frame(i int) []u8 {
	return xsp_frame_octets(1, u64(100 + i), '', false, false, '[emit channel="bench/s" [value [m i="${i}"]]]'.bytes()) or {
		panic(err)
	}
}

fn rs_send_later(mut c net.TcpConn, b []u8, after time.Duration) {
	time.sleep(after)
	c.write(b) or { panic(err) }
}

fn test_a_flow_is_frames_under_the_flow_gap_apart() {
	assert !fs_reader_flowing(0, 5_000_000) // no frame before this one
	assert fs_reader_flowing(5_000_000, 5_000_000 + fs_reader_flow_ns - 1)
	assert !fs_reader_flowing(5_000_000, 5_000_000 + fs_reader_flow_ns)
	mut srv := &FabricServer{}
	assert fs_reader_spin_for(srv, 5_000_000, 5_400_000) == fs_reader_spin_ns
	assert fs_reader_spin_for(srv, 5_000_000, 5_000_000 + 2 * fs_reader_flow_ns) == 0
	srv.reader_spin_ns = 70_000
	assert fs_reader_spin_for(srv, 5_000_000, 5_400_000) == 70_000
	srv.reader_spin_ns = -1 // off
	assert fs_reader_spin_for(srv, 5_000_000, 5_400_000) == 0
	assert fs_reader_spin_ns <= 1_000_000, 'a spin is bounded well under a scheduling quantum'
}

fn test_a_flowing_reader_takes_its_next_frame_without_parking() {
	mut s := rs_side(2000)
	mut c := s.c
	c.rd_spin_ns = 500_000_000 // the test's: long enough for the sender's sleep on a loaded box
	th := spawn rs_send_later(mut s.client, rs_frame(1), 3 * time.millisecond)
	st, b := fs_read_frame_view(mut c, 1 << 20)
	assert st == store.XspReadStatus.frame
	assert b == rs_frame(1)
	assert c.rd_spins == 1 && c.rd_spin_hits == 1, 'spins ${c.rd_spins} hits ${c.rd_spin_hits}'
	assert c.rd_spin_ns == 0, 'a spin is for one read'
	th.wait()
	// the frame after it, not armed: the parked read takes it as before
	th2 := spawn rs_send_later(mut s.client, rs_frame(2), 3 * time.millisecond)
	st2, b2 := fs_read_frame_view(mut c, 1 << 20)
	assert st2 == store.XspReadStatus.frame && b2 == rs_frame(2)
	assert c.rd_spins == 1 && c.rd_spin_hits == 1
	th2.wait()
}

fn test_a_spin_is_bounded_and_then_the_reader_parks() {
	mut s := rs_side(30)
	mut c := s.c
	c.rd_spin_ns = 4_000_000
	t0 := time.sys_mono_now()
	st, _ := fs_read_frame_view(mut c, 1 << 20)
	took := time.sys_mono_now() - t0
	assert st == store.XspReadStatus.idle
	assert c.rd_spins == 1 && c.rd_spin_hits == 0
	assert took >= 4_000_000, 'the spin ended early: ${took} ns'
	assert took < 2_000_000_000
	// an idle connection's next read does not spin
	st2, _ := fs_read_frame_view(mut c, 1 << 20)
	assert st2 == store.XspReadStatus.idle
	assert c.rd_spins == 1
}

fn test_a_spin_meets_a_frame_already_there_and_a_closed_peer() {
	mut s := rs_side(2000)
	mut c := s.c
	s.client.write(rs_frame(7)) or { panic(err) }
	time.sleep(5 * time.millisecond)
	c.rd_spin_ns = fs_reader_spin_ns
	st, b := fs_read_frame_view(mut c, 1 << 20)
	assert st == store.XspReadStatus.frame && b == rs_frame(7)
	assert c.rd_spin_hits == 1
	// the peer closes: the spin answers nothing and the read meets the end
	s.client.close() or {}
	time.sleep(5 * time.millisecond)
	c.rd_spin_ns = fs_reader_spin_ns
	st2, _ := fs_read_frame_view(mut c, 1 << 20)
	assert st2 == store.XspReadStatus.closed
}
