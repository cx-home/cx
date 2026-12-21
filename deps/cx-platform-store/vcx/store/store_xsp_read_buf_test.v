module store

import code

// cx-platform-store#61 (cell store-seat-134, 11-12): a client's read made ~118 KB of
// garbage for a reply of a few hundred bytes, and the collections it forced were the
// read row's p99 tail. One part: xsp_read_exact allocated a 4 KiB read buffer on each of
// its three calls a frame even when the frame's bytes were already buffered, and copied
// the rest of the buffer on every call. A frame whose bytes are buffered is read with no
// read buffer made and no copy of the bytes after it.
fn test_xsp_read_frame_from_buffered_bytes_makes_no_read_buffer() {
	f1 := sx_frame_text('reply', 1, '[get-result [doc id=a]]', false) or { panic('f1') }
	f2 := sx_frame_text('reply', 2, '[get-result [doc id=b [status open]]]', false) or { panic('f2') }
	f3 := sx_frame_text('error', 3, '[err code=x]', false) or { panic('f3') }
	mut h := code.NetHandle{}
	h.rbuf << f1
	h.rbuf << f2
	h.rbuf << f3
	store_counting = true
	defer {
		store_counting = false
	}
	b0 := xsp_read_bufs_made
	c0 := xsp_read_bytes_copied
	st1, r1 := xsp_read_frame(mut h, 1 << 20)
	st2, r2 := xsp_read_frame(mut h, 1 << 20)
	st3, r3 := xsp_read_frame(mut h, 1 << 20)
	assert st1 == .frame && st2 == .frame && st3 == .frame
	assert r1 == f1, 'frame 1 reads back byte-identical'
	assert r2 == f2, 'frame 2 reads back byte-identical'
	assert r3 == f3, 'frame 3 reads back byte-identical'
	assert h.rbuf.len == 0, 'every buffered byte consumed'
	assert xsp_read_bufs_made - b0 == 0, 'no read buffer is made while the bytes are buffered (made ${xsp_read_bufs_made - b0})'
	assert xsp_read_bytes_copied - c0 <= u64(f1.len + f2.len + f3.len), 'the bytes after a part are not copied again on every part (copied ${xsp_read_bytes_copied - c0} for ${f1.len + f2.len + f3.len} frame bytes)'
}

// cx-platform-store#69 (box-1's bisect, 11-14: the stall commit is 10c0113, which added these
// two counters): every thread that reads a frame wrote the same two process globals, a shared
// cache line on the read path of all 64 writers and the move's freeze. With counting off (the
// default; only the test above turns it on) a frame read writes no process-global counter.
fn test_a_frame_read_writes_no_process_counter_while_counting_is_off() {
	assert !store_counting, 'counting is off by default'
	f1 := sx_frame_text('reply', 1, '[get-result [doc id=a]]', false) or { panic('f1') }
	f2 := sx_frame_text('reply', 2, '[get-result [doc id=b]]', false) or { panic('f2') }
	mut h := code.NetHandle{}
	h.rbuf << f1
	h.rbuf << f2
	b0 := xsp_read_bufs_made
	c0 := xsp_read_bytes_copied
	st1, r1 := xsp_read_frame(mut h, 1 << 20)
	st2, r2 := xsp_read_frame(mut h, 1 << 20)
	assert st1 == .frame && st2 == .frame
	assert r1 == f1 && r2 == f2, 'both frames read back byte-identical'
	assert xsp_read_bufs_made == b0, 'xsp_read_bufs_made moved by ${xsp_read_bufs_made - b0} with counting off'
	assert xsp_read_bytes_copied == c0, 'xsp_read_bytes_copied moved by ${xsp_read_bytes_copied - c0} with counting off'
}
