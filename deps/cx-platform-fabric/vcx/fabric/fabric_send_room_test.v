module fabric

import code { NetHandle }
import net
import time

// cx-platform-fabric#11 (fan-out to 100 subscribers: 3.3 us a subscriber on
// box-p, 0.39 ms to the last): a paced frame's send from the publisher's
// reader asked the socket twice first — its send buffer's size and the octets
// not yet sent — because a send on macOS waits once the buffer is short of
// the frame: three system calls a subscriber. The kernel only takes octets
// out of the buffer between two asks, so after one ask the connection knows
// room it can use without asking again; it spends half of what it saw (the
// other half is the margin for a buffer the kernel resizes) and asks again
// when that is used. A send still never waits.

struct SrSide {
mut:
	client &net.TcpConn
	c      &FsConn
}

fn sr_side() SrSide {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	client.set_read_timeout(5 * time.second)
	return SrSide{
		client: client
		c:      &FsConn{
			id:     1
			open:   true
			handle: &NetHandle{
				kind:      'socket'
				transport: 'tcp'
				is_open:   true
				conn:      side
			}
		}
	}
}

fn test_small_frames_ask_the_socket_once_in_many() {
	mut s := sr_side()
	mut c := s.c
	frame := []u8{len: 120, init: u8(index)}
	mut tmp := []u8{len: 4096}
	mut got := 0
	for _ in 0 .. 200 {
		assert fs_send_inline(mut c, frame) == frame.len
		// the peer keeps up
		for got < c.snd_sent {
			n := s.client.read(mut tmp) or { break }
			got += n
		}
	}
	assert c.snd_sent == 200 * frame.len && got == c.snd_sent
	$if macos {
		assert c.snd_asks >= 1 && c.snd_asks <= 4, '${c.snd_asks} asks for 200 small sends'
	}
}

fn test_a_send_never_waits_on_a_peer_that_reads_nothing() {
	mut s := sr_side()
	mut c := s.c
	frame := []u8{len: 1024, init: u8(index)}
	t0 := time.sys_mono_now()
	mut sent := 0
	mut refused := 0
	for _ in 0 .. 20000 {
		n := fs_send_inline(mut c, frame)
		if n == 0 {
			refused++
			if refused > 50 {
				break
			}
			continue
		}
		assert n == frame.len
		sent += n
	}
	took := time.sys_mono_now() - t0
	assert refused > 50, 'the socket took ${sent} octets from a peer that reads nothing and never refused'
	assert took < 2_000_000_000, 'a send waited: ${took} ns'
	assert sent < 20000 * 1024
	// the peer reads: the connection asks again and sends again
	mut tmp := []u8{len: 65536}
	mut got := 0
	for got < sent {
		n := s.client.read(mut tmp) or { break }
		got += n
	}
	assert got == sent
	time.sleep(20 * time.millisecond)
	assert fs_send_inline(mut c, frame) == frame.len
	// a frame larger than the room is refused, not waited for
	big := []u8{len: 64 * 1024 * 1024}
	t1 := time.sys_mono_now()
	assert fs_send_inline(mut c, big) < big.len
	assert time.sys_mono_now() - t1 < 2_000_000_000
}

fn test_a_writers_take_ends_the_room_an_inline_send_saw() {
	mut s := sr_side()
	mut c := s.c
	assert fs_send_inline(mut c, []u8{len: 100}) == 100
	$if macos {
		assert c.snd_room > 0
	}
	c.oq << []u8{len: 10}
	c.oq_sid << i64(-1)
	c.oq_bytes += 10
	held, _ := fs_writer_take(mut c)
	assert held.len == 1
	assert c.snd_room == 0 && c.snd_used == 0
}
