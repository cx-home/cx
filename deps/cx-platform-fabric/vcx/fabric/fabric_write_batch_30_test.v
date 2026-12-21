module fabric

import code { NetHandle }
import net
import sync
import time

// https://github.com/cx-home/cx-platform-fabric/issues/30 (the same-defect
// sweep from cx-platform-store#192): a subscriber's backlog must not leave
// the daemon as one socket write a frame — on the store daemon that shape
// (about 32,000 writes of about 256 bytes) stood 30 s unsent in the kernel's
// send buffer on box-p's loopback about one stream in eight. 1,002 frames
// queued before the connection's writer starts leave in 20 writes or fewer,
// whole and in order (the store's store_xsp_write_batch_192_test.v shape).

const wb30_frames = 1002
const wb30_frame_len = 256

fn wb30_frame(k int) []u8 {
	mut b := []u8{len: wb30_frame_len, init: u8(`a` + k % 26)}
	tag := '<${k:05}>'.bytes()
	for i, ch in tag {
		b[i] = ch
	}
	return b
}

fn wb30_read(mut c net.TcpConn, want int, ms int) []u8 {
	c.set_read_timeout(ms * time.millisecond)
	mut got := []u8{cap: want}
	mut buf := []u8{len: 65536}
	for got.len < want {
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
	}
	return got
}

fn wb30_run(frames int) (i64, bool, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		handle:      &NetHandle{
			kind:      'socket'
			transport: 'tcp'
			is_open:   true
			conn:      side
		}
	}
	mut c := srv.conns[1] or { panic('no connection') }
	mut want := []u8{cap: frames * wb30_frame_len}
	srv.mu.lock()
	for k in 0 .. frames {
		f := wb30_frame(k)
		want << f
		fs_send_locked(mut srv, 1, f)
	}
	srv.mu.unlock()
	queued := c.oq.len
	spawn fs_conn_writer(mut srv, mut c)
	got := wb30_read(mut client, want.len, 5000)
	writes := c.out_writes
	srv.mu.lock()
	fs_close_conn_locked(mut srv, 1)
	srv.mu.unlock()
	client.close() or {}
	l.close() or {}
	return writes, got == want, queued
}

fn test_1002_frames_queued_before_the_writer_starts_leave_in_20_writes_or_fewer() {
	writes, whole, queued := wb30_run(wb30_frames)
	eprintln('WB30 frames=${wb30_frames} frame-len=${wb30_frame_len} queued=${queued} writes=${writes} whole-in-order=${whole}')
	assert queued == wb30_frames
	assert whole, 'the frames did not arrive whole and in order'
	assert writes <= 20, '${wb30_frames} queued frames left in ${writes} writes'
}

// a backlog above one take: 32,000 frames of 256 bytes (the store stream that
// stood) — a take is many frames, so the writes are few
fn test_a_32000_frame_backlog_leaves_in_40_writes_or_fewer() {
	n := 32000
	writes, whole, queued := wb30_run(n)
	bound := 40 // 32 takes of 256 KiB carry it; one frame a take is 32,000
	eprintln('WB30 frames=${n} frame-len=${wb30_frame_len} queued=${queued} writes=${writes} bound=${bound} whole-in-order=${whole}')
	assert whole, 'the frames did not arrive whole and in order'
	assert writes <= bound, '${n} queued frames left in ${writes} writes (bound ${bound})'
}
