module store

import code
import net

// cx-platform-store#61 (store-read-a, 11-28): a point read's p99 is the client's collector — a
// cycle every ~31-39 gets on the read row (store-perf's VGC_GCTRACE p7 trace, 11-23; the stage
// meter of 11-25) — so every byte a get allocates moves the tail. Reading ONE reply frame off a
// live connection (the read row's case: the reply arrives after the request, the connection's
// buffer empty) made a 4 KiB read buffer, then the frame in four pieces — its 13-byte head, its
// principal + length, its payload — and once more whole, joined from the three: ~4.1 KiB plus
// twice the frame's bytes for a frame of a few hundred (6,292 bytes for a 910-byte frame on box-p,
// store main 927e6ce: 6.9x). A frame read off the socket costs the frame's bytes once (the frame it
// answers) plus the socket read's own bookkeeping, at most twice the frame's bytes, and the
// connection's buffer is reused between frames: no read buffer is made once the connection has
// read its first frame.

fn ra_pair() ?(&net.TcpConn, &net.TcpConn) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return none }
	defer {
		l.close() or {}
	}
	addr := l.addr() or { return none }
	mut c := net.dial_tcp(addr.str()) or { return none }
	mut s := l.accept() or { return none }
	return c, s
}

// ra_bytes answers the bytes this thread allocated reading `frames.len` frames, each written on
// the server side of the pair just before the client side reads it (the connection's buffer is
// empty at each frame's first byte, as for the reply to a request)
fn ra_bytes(mut h code.NetHandle, mut s net.TcpConn, frames [][]u8) (u64, bool) {
	b0 := gc_thread_allocated()
	mut ok := true
	for f in frames {
		s.write(f) or { return 0, false }
		st, r := xsp_read_frame(mut h, 1 << 20)
		if st != .frame || r.len != f.len {
			ok = false
		}
	}
	return gc_thread_allocated() - b0, ok
}

fn test_a_reply_frame_read_off_the_socket_costs_its_bytes_once() {
	mut c, mut s := ra_pair() or {
		eprintln('skip: no loopback socket')
		return
	}
	defer {
		c.close() or {}
		s.close() or {}
	}
	// the read row's reply: a [doc …] with an ast_bin body of a few hundred bytes (861 B frame
	// on 11-25's meter)
	body := 'deadbeef'.repeat(96)
	payload := '[get-result [doc hash="cxh1:${'ab'.repeat(32)}" present=true [body::bytes 0x${body}]]]'
	mut frames := [][]u8{}
	for i in 0 .. 64 {
		frames << sx_frame_text('reply', i64(i + 1), payload, false) or { panic('frame') }
	}
	mut h := code.NetHandle{
		conn: c
	}
	// warm: the connection's first frame may size its buffer
	_, wok := ra_bytes(mut h, mut s, frames[..1])
	assert wok, 'the warm frame reads back whole'
	spent, ok := ra_bytes(mut h, mut s, frames[1..])
	assert ok, 'every frame reads back whole'
	n := u64(frames.len - 1)
	per := spent / n
	flen := u64(frames[1].len)
	if spent == 0 {
		eprintln('skip: this collector counts no thread allocation')
		return
	}
	assert per <= 2 * flen, 'a ${flen}-byte frame read off the socket allocated ${per} bytes a frame (${spent} for ${n}); the bound is twice its bytes, ${2 * flen}'
	assert h.rbuf.len == 0, 'every byte the server wrote was read'
}

fn test_frames_split_across_reads_and_coalesced_in_one_read_read_back_byte_identical() {
	mut c, mut s := ra_pair() or {
		eprintln('skip: no loopback socket')
		return
	}
	defer {
		c.close() or {}
		s.close() or {}
	}
	f1 := sx_frame_text('reply', 1, '[get-result [doc id=a]]', false) or { panic('f1') }
	f2 := sx_frame_text('reply', 2, '[get-result [doc id=b [status open]]]', false) or { panic('f2') }
	big := sx_frame_text('reply', 3, '[get-result [doc body="${'x'.repeat(300000)}"]]', false) or {
		panic('big')
	}
	mut h := code.NetHandle{
		conn: c
	}
	// f1 in three writes cut inside its head and its payload; f2 and the 300 KB frame in one write
	s.write(f1[..5]) or { panic('w') }
	mut parts := []u8{}
	parts << f1[5..20]
	s.write(parts) or { panic('w') }
	s.write(f1[20..]) or { panic('w') }
	st1, r1 := xsp_read_frame(mut h, 1 << 20)
	assert st1 == .frame && r1 == f1, 'a frame cut across three reads reads back byte-identical'
	mut both := []u8{}
	both << f2
	both << big
	t1 := spawn ra_write(mut s, both)
	st2, r2 := xsp_read_frame(mut h, 1 << 20)
	st3, r3 := xsp_read_frame(mut h, 1 << 20)
	assert st2 == .frame && r2 == f2, 'the first of two frames in one write reads back byte-identical'
	assert st3 == .frame && r3 == big, 'a 300 KB frame after it reads back byte-identical'
	t1.wait()
	assert h.rbuf.len == 0
	assert h.rbuf.cap <= 1048576, 'a large reply does not leave a buffer past 1 MiB on the connection'
	// an oversized frame is refused (closed), as before
	t2 := spawn ra_write(mut s, big)
	st4, _ := xsp_read_frame(mut h, 1000)
	assert st4 == .closed, 'a frame past max_bytes is refused'
	c.close() or {}
	t2.wait()
}

fn ra_write(mut s net.TcpConn, b []u8) {
	s.write(b) or {}
}
