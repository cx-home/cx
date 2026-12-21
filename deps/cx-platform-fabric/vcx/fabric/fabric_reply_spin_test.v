module fabric

import code { NetHandle, xsp_frame_octets, xsp_type_code_of }
import cx
import net
import store
import sync
import time

// https://github.com/cx-home/cx-platform-fabric/issues/32 — a served
// $fabric:publish from a held link cost ~56 us (box-p, 1 KB, ack on-process),
// of which the client's own code is ~5 us and the daemon's CPU ~11 us; the
// rest is the client parked in its reply read (select: 60 % of the client
// thread's samples over 30,000 publishes) and its wake-up when the ack lands.
// The daemon's reader already looks at its socket without parking for a
// paced flow (fs_read_spin, #11). A request turn's reply read now does the
// same: it looks at the socket for up to the handle's reply_spin_ns
// (fab_remote_reply_spin_ns; CX_FABRIC_REPLY_SPIN_NS, -1 = off) before it
// parks; any other read (a receive's parked consumer, a serve pump) never
// spins, and a TLS or unix connection never does.

struct RpSide {
mut:
	peer &net.TcpConn
	fr   &FabricRemote
}

fn rp_side() RpSide {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut peer := l.accept() or { panic(err) }
	return RpSide{
		peer: peer
		fr:   &FabricRemote{
			handle:  1
			open:    true
			mu:      sync.new_mutex()
			rmu:     sync.new_mutex()
			wmu:     sync.new_mutex()
			want:    map[i64]bool{}
			replies: map[i64]cx.Element{}
			net:     &NetHandle{
				kind:             'socket'
				transport:        'tcp'
				is_open:          true
				conn:             client
				read_deadline_ms: fab_remote_read_tick_ms
			}
		}
	}
}

fn rp_reply(sid u64, text string) []u8 {
	tcode := xsp_type_code_of('reply') or { panic('no reply type code') }
	return xsp_frame_octets(tcode, sid, '', false, false, text.bytes()) or { panic(err) }
}

fn rp_send_later(mut c net.TcpConn, b []u8, after time.Duration) {
	time.sleep(after)
	c.write(b) or { panic(err) }
}

// the peer reads the request frame, waits, then answers it on stream `sid`
fn rp_answer(mut c net.TcpConn, sid u64, after time.Duration) {
	mut buf := []u8{len: 4096}
	c.read(mut buf) or { panic(err) }
	time.sleep(after)
	c.write(rp_reply(sid, '[receipt seq=7]')) or { panic(err) }
}

fn test_the_reply_spin_is_named_and_bounded() {
	assert fab_remote_reply_spin_ns > 0
	assert fab_remote_reply_spin_ns <= 1_000_000, 'a spin is bounded well under a scheduling quantum'
	assert fab_remote_reply_spin_of('') == fab_remote_reply_spin_ns
	assert fab_remote_reply_spin_of('-1') == 0, '-1 = off'
	assert fab_remote_reply_spin_of('0') == 0
	assert fab_remote_reply_spin_of('70000') == 70_000
	assert fab_remote_reply_spin_of('5000000000') == 1_000_000, 'never past the bound'
	assert fab_remote_reply_spin_of('x') == fab_remote_reply_spin_ns
}

fn test_a_reply_read_that_spins_takes_its_frame_without_parking() {
	mut s := rp_side()
	mut fr := s.fr
	th := spawn rp_send_later(mut s.peer, rp_reply(1, '[receipt seq=1]'), 3 * time.millisecond)
	// the test's spin: long enough for the sender's sleep on a loaded box
	st, b := fab_remote_read_frame(mut fr, 2000, 500_000_000)
	assert st == store.XspReadStatus.frame
	assert b == rp_reply(1, '[receipt seq=1]')
	assert fr.rd_spins == 1 && fr.rd_spin_hits == 1, 'spins ${fr.rd_spins} hits ${fr.rd_spin_hits}'
	th.wait()
	// a read with no spin parks in its read as before
	th2 := spawn rp_send_later(mut s.peer, rp_reply(2, '[receipt seq=2]'), 3 * time.millisecond)
	st2, b2 := fab_remote_read_frame(mut fr, 2000, 0)
	assert st2 == store.XspReadStatus.frame && b2 == rp_reply(2, '[receipt seq=2]')
	assert fr.rd_spins == 1 && fr.rd_spin_hits == 1
	th2.wait()
}

fn test_a_reply_spin_is_bounded_and_then_the_read_parks() {
	mut s := rp_side()
	mut fr := s.fr
	t0 := time.sys_mono_now()
	st, _ := fab_remote_read_frame(mut fr, 30, 4_000_000)
	took := time.sys_mono_now() - t0
	assert st == store.XspReadStatus.idle
	assert fr.rd_spins == 1 && fr.rd_spin_hits == 0
	assert took >= 4_000_000, 'the spin ended early: ${took} ns'
	assert took < 2_000_000_000
	// a frame longer than one spin's read: the rest is read whole after it
	big := rp_reply(3, '[receipt note="${'y'.repeat(20000)}"]')
	th := spawn rp_send_later(mut s.peer, big, 2 * time.millisecond)
	st2, b2 := fab_remote_read_frame(mut fr, 2000, 500_000_000)
	assert st2 == store.XspReadStatus.frame && b2 == big
	assert fr.rd_spin_hits == 1
	th.wait()
}

fn test_a_request_turn_spins_for_its_reply() {
	mut s := rp_side()
	mut fr := s.fr
	fr.reply_spin_ns = 500_000_000 // the test's: long enough for the peer's sleep
	th := spawn rp_answer(mut s.peer, 1, 3 * time.millisecond)
	out := fab_remote_request(mut fr, cx.mk_element(cx.Element{ name: 'declared' }))
	th.wait()
	assert out.is_element() && out.element().name == 'receipt', '${out}'
	assert fr.rd_spins == 1 && fr.rd_spin_hits == 1, 'spins ${fr.rd_spins} hits ${fr.rd_spin_hits}'
	// off: the same turn parks in its read
	fr.reply_spin_ns = 0
	th2 := spawn rp_answer(mut s.peer, 2, 3 * time.millisecond)
	out2 := fab_remote_request(mut fr, cx.mk_element(cx.Element{ name: 'declared' }))
	th2.wait()
	assert out2.is_element() && out2.element().name == 'receipt'
	assert fr.rd_spins == 1
}
