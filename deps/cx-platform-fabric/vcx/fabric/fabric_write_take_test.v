module fabric

import sync

// cx-platform-fabric#11 (the 10-publisher rate row's peak memory: 239-262 MB
// with batched emit turns against NATS core's 44-48, box-p r3x / r4x): a
// connection's writer took EVERYTHING queued and copied it into one buffer
// for its write (fs_writer_image). An emit's event frame is one array shared
// by every subscriber's queue, so a row's 20,000 events of 1 KB stand in the
// queues once (20 MB) — but a writer that fell behind copied its whole
// backlog, and ten writers held ten such buffers. The writer takes at most
// fs_write_take_bytes a write (fs_writer_take): what is left stays queued,
// still shared, and its buffer stays that small.

fn wt_conn() (&FabricServer, &FsConn) {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
	}
	c := srv.conns[1] or { panic('no connection') }
	return srv, c
}

fn wt_frame(k int, n int) []u8 {
	mut b := []u8{len: n, init: u8(k)}
	b[0] = u8(k >> 8)
	return b
}

fn test_a_writer_takes_at_most_the_bound_a_write() {
	mut srv, mut c := wt_conn()
	n := 3 * fs_write_take_bytes / 1024 + 7
	for k in 0 .. n {
		fs_send_stream_locked(mut srv, 1, wt_frame(k, 1024), i64(k))
	}
	assert c.oq_bytes == n * 1024
	mut seen := 0
	mut takes := 0
	for {
		held, sids := fs_writer_take(mut c)
		if held.len == 0 {
			break
		}
		takes++
		mut bytes := 0
		for j, f in held {
			assert f == wt_frame(seen + j, 1024), 'frame ${seen + j} out of order'
			assert sids[j] == i64(seen + j)
			bytes += f.len
		}
		assert bytes <= fs_write_take_bytes, 'a take of ${bytes} octets'
		seen += held.len
		// the octets in the writer's hands and the octets still queued
		assert c.oq_flight_bytes == bytes
		assert c.oq_bytes == (n - seen) * 1024
	}
	assert seen == n
	assert takes == 4, '${takes} takes'
	assert c.oq_bytes == 0 && c.oq.len == 0 && c.oq_sid.len == 0
}

fn test_a_queue_under_the_bound_is_one_take() {
	mut srv, mut c := wt_conn()
	for k in 0 .. 5 {
		fs_send_stream_locked(mut srv, 1, wt_frame(k, 100), -1)
	}
	held, sids := fs_writer_take(mut c)
	assert held.len == 5 && sids == [i64(-1), -1, -1, -1, -1]
	assert c.oq_flight_bytes == 500 && c.oq_bytes == 0 && c.oq.len == 0
	h2, _ := fs_writer_take(mut c)
	assert h2.len == 0 && c.oq_flight_bytes == 0
}

fn test_a_frame_above_the_bound_is_a_take_of_its_own() {
	mut srv, mut c := wt_conn()
	fs_send_stream_locked(mut srv, 1, wt_frame(1, 100), -1)
	fs_send_stream_locked(mut srv, 1, wt_frame(2, fs_write_take_bytes + 5), -1)
	fs_send_stream_locked(mut srv, 1, wt_frame(3, 100), -1)
	a, _ := fs_writer_take(mut c)
	assert a.len == 1 && a[0].len == 100
	b, _ := fs_writer_take(mut c)
	assert b.len == 1 && b[0].len == fs_write_take_bytes + 5
	assert c.oq_flight_bytes == fs_write_take_bytes + 5 && c.oq_bytes == 100
	d, _ := fs_writer_take(mut c)
	assert d.len == 1 && d[0] == wt_frame(3, 100)
	// the frames a test reads off the queue come from the same place
	fs_send_stream_locked(mut srv, 1, wt_frame(4, 10), -1)
	got := c.out_pop() or { panic('no frame') }
	assert got == wt_frame(4, 10)
}
