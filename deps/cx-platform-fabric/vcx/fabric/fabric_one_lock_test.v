module fabric

import code { NetHandle, xsp_frame_octets }
import net
import sync
import time

// cx-platform-fabric#11 (ten publishers 32k events/s against NATS core's
// 320k, box-p r9x): after every frame's turn a connection's reader took srv.mu
// twice more — fs_drain_pumps and fs_drain_rotations each lock it to look at
// a queue that an emit never fills — three takes a frame of the lock every
// publisher's turn waits on. The reader reads both queues' lengths under the
// turn's lock and drains only one that holds something.

struct OlPair {
mut:
	l      &net.TcpListener
	client &net.TcpConn
	srv    &FabricServer
}

// ol_pair — a fabric server whose connection 1 is one end of a loopback TCP pair
fn ol_pair() !OlPair {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	addr := l.addr()!
	mut client := net.dial_tcp(addr.str())!
	mut side := l.accept()!
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		principal:   'did:key:pub'
		tenant:      't'
		handle:      &NetHandle{
			kind:      'socket'
			transport: 'tcp'
			is_open:   true
			conn:      side
		}
	}
	return OlPair{
		l:      l
		client: client
		srv:    srv
	}
}

// ol_read_frames — reads until `n` whole frames came or 3 s passed; the frames' count
fn ol_read_frames(mut c net.TcpConn, n int) int {
	c.set_read_timeout(100 * time.millisecond)
	mut got := []u8{}
	mut buf := []u8{len: 65536}
	mut frames := 0
	mut at := 0
	t0 := time.sys_mono_now()
	for frames < n && time.sys_mono_now() - t0 < 3_000_000_000 {
		rd := c.read(mut buf) or { 0 }
		if rd > 0 {
			got << buf[..rd]
		}
		for got.len - at >= 17 {
			plen := (int(got[at + 11]) << 8) | int(got[at + 12])
			if got.len - at < 17 + plen {
				break
			}
			mut l := 0
			for i in at + 13 + plen .. at + 17 + plen {
				l = (l << 8) | int(got[i])
			}
			if got.len - at < 17 + plen + l {
				break
			}
			at += 17 + plen + l
			frames++
		}
	}
	return frames
}

fn test_a_reader_takes_the_server_lock_once_a_frame_when_nothing_is_queued() {
	mut p := ol_pair() or { panic(err) }
	mut c := p.srv.conns[1] or { panic('no connection') }
	spawn fs_conn_writer(mut p.srv, mut c)
	spawn fs_conn_reader(mut p.srv, mut c)
	// 40 emits (refused: the principal holds no grant — a turn all the same),
	// a scanned one and one the general path takes, in turn
	mut out := []u8{}
	for i in 0 .. 20 {
		out << xsp_frame_octets(1, u64(100 + i), '', false, false, '[emit channel="coord/f" [value [m i="${i}"]]]'.bytes()) or {
			panic(err)
		}
		out << xsp_frame_octets(1, u64(200 + i), '', false, false, '[emit channel="coord/f" [value [m i=${i}]]]'.bytes()) or {
			panic(err)
		}
	}
	p.client.write(out) or { panic(err) }
	assert ol_read_frames(mut p.client, 40) == 40, 'every emit is answered'
	p.srv.mu.lock()
	looks := p.srv.drain_looks
	p.srv.mu.unlock()
	assert looks == 0, 'the reader took srv.mu ${looks} times to look at empty queues'
	// a turn that queues a delivery is drained by its reader
	p.srv.mu.lock()
	p.srv.pump_q << 999 // no such subscription: the pump finds nothing to do
	p.srv.mu.unlock()
	one := xsp_frame_octets(1, 300, '', false, false, '[emit channel="coord/f" [value [m]]]'.bytes()) or {
		panic(err)
	}
	p.client.write(one) or { panic(err) }
	assert ol_read_frames(mut p.client, 1) == 1
	t0 := time.sys_mono_now()
	for time.sys_mono_now() - t0 < 2_000_000_000 {
		p.srv.mu.lock()
		left := p.srv.pump_q.len
		p.srv.mu.unlock()
		if left == 0 {
			break
		}
		time.sleep(time.millisecond)
	}
	p.srv.mu.lock()
	assert p.srv.pump_q.len == 0, 'a queued delivery was left on the queue'
	assert p.srv.drain_looks >= 2
	fs_close_conn_locked(mut p.srv, 1)
	p.srv.mu.unlock()
}
