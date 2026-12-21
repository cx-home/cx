module store

// store.md §10.1 Resident memory (cx-platform-store#58): a connection's outbound queue holds a frame
// only until its writer has sent it. The queue is a buffered channel (1,024 slots); a sent frame's
// bytes stayed reachable from its slot until the slot was reused, so a bulk load's replies — one
// 850 KB docs-put-result (10,000 addresses) a batch — were all still live after the load: the
// daemon's span census after reference#22's 1,000,000-document load (cell release-epic-427) held
// exactly 100 live objects of 850,042 bytes, one per batch, 85 MB of its 176 MB live heap.

fn or_live() i64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return i64(u.total_bytes)
}

fn or_send_and_drain(mut c SxConn, n int, size int) {
	for i in 0 .. n {
		sx_out_push(mut c, []u8{len: size, init: u8(i)}) or { panic('push') }
		mut f := sx_out_pop(mut c) or { panic('pop') }
		assert f.b.len == size
		sx_out_sent(mut f)
	}
}

fn test_a_sent_frame_is_not_kept_alive_by_the_outbound_queue() {
	mut c := &SxConn{
		id:   1
		open: true
		out:  sx_out_queue()
	}
	or_send_and_drain(mut c, 4, 1024) // warm
	before := or_live()
	or_send_and_drain(mut c, 64, 1 << 20) // 64 replies of 1 MB, each sent before the next
	after := or_live()
	grew := (after - before) / 1048576
	assert grew < 8, 'the outbound queue keeps ${grew} MB of frames it already sent alive (64 x 1 MB sent)'
}
