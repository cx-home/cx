module fabric

import sync

// cx-platform-fabric#11 (the transient rows' rate, 1 KB events to 10
// subscribers): the wedged bound counted FRAMES (fs_out_cap 1024, about 1 MB of
// 1 KB events), so a subscriber whose writer was a few milliseconds behind a
// publisher at ~19k events/s was closed as wedged mid-row (lever 6, box-p
// f11er7: 4 of 5 passes; f11dk6: "outbound queue wedged — closing" on all 10
// subscribers). NATS core's slow-consumer bound is BYTES pending, 64 MB a
// connection (max_pending). The wedged bound is fs_out_cap_bytes octets queued
// and in the writer's hands, however many frames that is.

fn ob_srv() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:   1
		open: true
	}
	return srv
}

fn test_the_wedged_bound_is_bytes_not_frames() {
	assert fs_out_cap_bytes == 64 * 1024 * 1024
	mut srv := ob_srv()
	for i in 0 .. 8192 {
		fs_send_locked(mut srv, 1, 'frame ${i}'.bytes())
	}
	mut c := srv.conns[1] or { panic('no connection') }
	assert c.open, '8192 small frames (well under ${fs_out_cap_bytes} bytes) closed the connection as wedged'
	assert c.oq.len == 8192
}

fn test_a_connection_past_the_byte_bound_is_closed_as_wedged() {
	mut srv := ob_srv()
	mib := []u8{len: 1024 * 1024}
	for _ in 0 .. fs_out_cap_bytes / mib.len {
		fs_send_locked(mut srv, 1, mib)
	}
	mut c := srv.conns[1] or { panic('no connection') }
	assert c.open, 'a connection exactly ${fs_out_cap_bytes} bytes behind was closed'
	fs_send_locked(mut srv, 1, [u8(1)])
	assert !c.open, 'a connection past ${fs_out_cap_bytes} bytes behind was not closed'
}

fn test_bytes_in_the_writers_hands_count_toward_the_bound() {
	mut srv := ob_srv()
	mut c := srv.conns[1] or { panic('no connection') }
	c.oq_flight_bytes = fs_out_cap_bytes - 4
	fs_send_locked(mut srv, 1, [u8(1), 2, 3, 4])
	assert c.open
	fs_send_locked(mut srv, 1, [u8(5)])
	assert !c.open, 'bytes the writer holds were not counted toward the wedged bound'
}
