module store

import code
import net
import sync
import sync.stdatomic
import time

// cx-platform-store#192 (box-p-rs192do / box-p-rs192dp, 12-12). A long query stream stood 30 s near
// its end with the daemon's work done: its writer had written all 32,023 frames of the stream
// (8.2 MB) to the socket, 660 KB of them sat unsent in the kernel's send buffer of the daemon's
// side, the client's receive queue was empty, and pings and pongs still crossed. Each frame was
// its own write, so its own segment (TCP_NODELAY): 32,000 segments of ~256 bytes. With the frames
// already queued leaving in ONE write the stand did not come back (box-p-rs192dp: 15 rounds beside
// the same build without it).
//
// wb192: frames queued before the writer takes its first leave in few writes, whole and in order.
fn wb192_conn(mine &net.TcpConn) &SxConn {
	now := sx_now_ms()
	mut c := &SxConn{
		id:          1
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
	h.read_deadline_ms = 50
	c.handle = h
	return c
}

fn wb192_read(mut peer net.TcpConn, want int) []u8 {
	mut got := []u8{cap: want}
	mut buf := []u8{len: 65536}
	peer.set_read_timeout(5 * time.second)
	for got.len < want {
		n := peer.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
	}
	return got
}

fn test_frames_already_queued_leave_in_few_writes_whole_and_in_order() {
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{
			liveness_ms:     300
			handshake_ms:    30000
			max_frame_bytes: 16777216
		}
	}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr') }).port() or { panic('port') }
	mut peer := net.dial_tcp('127.0.0.1:${port}') or { panic('dial: ${err}') }
	mut mine := l.accept() or { panic('accept: ${err}') }
	l.close() or {}
	mut c := wb192_conn(mine)
	srv.mu.lock()
	srv.conns[c.id] = c
	srv.mu.unlock()
	frames := 1000
	mut want := []u8{}
	for i in 0 .. frames {
		b := '[r n=${i:06} [doc id=b-${i} [status held] [title \'quick brown fox ${i} jumps over the lazy dog, ${i} times over\']]]\n'.bytes()
		want << b
		sx_out_push(mut c, b) or { panic('push ${i}: ${err}') }
	}
	// one frame larger than a batch goes out alone, between its neighbours
	big := []u8{len: sx_write_batch + 4096, init: u8(`a` + index % 26)}
	want << big
	sx_out_push(mut c, big) or { panic('push big: ${err}') }
	tail := '[r n=last]\n'.bytes()
	want << tail
	sx_out_push(mut c, tail) or { panic('push tail: ${err}') }
	wr := spawn sx_conn_writer(mut srv, mut c)
	got := wb192_read(mut peer, want.len)
	calls := stdatomic.load_u64(&c.t_calls)
	wrote := stdatomic.load_u64(&c.t_wrote)
	srv.mu.lock()
	sx_close_c_locked(mut srv, mut c)
	srv.mu.unlock()
	wr.wait()
	peer.close() or {}
	mine.close() or {}
	println('wb192: ${frames + 2} frames, ${want.len} bytes, in ${calls} writes')
	assert got.len == want.len, 'the peer read ${got.len} of ${want.len} bytes'
	assert got == want, 'the bytes the peer read are not the frames in their order'
	assert wrote == u64(frames + 2), 'the writer counts ${wrote} frames written, ${frames + 2} queued'
	assert calls <= u64(frames / 8), '${frames + 2} frames queued before the writer started left in ${calls} writes (want the queued frames in one write, up to ${sx_write_batch} bytes: at most ${frames / 8}) — each frame its own segment is the shape that stood 30 s in the kernel on box-p (cx-platform-store#192)'
}
