module fabric

import code { bus_str, xsp_text_frame_bytes }
import sync

// cx-platform-fabric#11 (the rate rows, 10 subscribers: 43k events/s of 1 KB
// against NATS core's 139k with one publisher, 32k against 320k with ten,
// box-p r9x): an emit gave each subscriber a copy of the event frame with the
// subscriber's stream id (fs_frame_for_stream), made on the publisher's
// reader under srv.mu — ten 1 KB allocations and copies an event under the
// lock every publisher's turn takes. The emit queues ONE frame on every
// subscriber's connection with the subscriber's stream id beside it
// (fs_send_stream_locked, FsConn.oq_sid), and each connection's writer
// writes the id into the copy it makes anyway for its write
// (fs_writer_image, fs_stamp_stream).

fn sf_server(n int) &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	for k in 1 .. n + 1 {
		srv.conns[k] = &FsConn{
			id:          k
			open:        true
			established: true
		}
		srv.subs[100 + k] = &FsSub{
			id:      100 + k
			conn_id: k
			channel: 't/coord/f'
			label:   'coord/f'
			active:  true
		}
	}
	return srv
}

fn test_an_emit_queues_one_frame_for_every_subscriber() {
	mut srv := sf_server(3)
	value := bus_str('a value')
	fs_fan_out_locked(mut srv, [101, 102, 103], value)
	mut c1 := srv.conns[1] or { panic('no connection') }
	mut c2 := srv.conns[2] or { panic('no connection') }
	mut c3 := srv.conns[3] or { panic('no connection') }
	assert c1.oq.len == 1 && c2.oq.len == 1 && c3.oq.len == 1
	assert c1.oq[0].data == c2.oq[0].data && c2.oq[0].data == c3.oq[0].data, 'each subscriber was queued its own copy'
	assert c1.oq_sid == [i64(101)] && c2.oq_sid == [i64(102)] && c3.oq_sid == [i64(103)]
	// what each connection sends is the frame encoded for its subscription
	for k in 1 .. 4 {
		mut c := srv.conns[k] or { panic('no connection') }
		got := c.out_pop() or { panic('no frame') }
		want := xsp_text_frame_bytes('event', 100 + k, fs_event_payload('coord/f', 0, value)) or {
			panic('encode')
		}
		assert got == want, 'connection ${k}'
		assert c.oq.len == 0 && c.oq_sid.len == 0 && c.oq_bytes == 0
	}
	// a seeded fan-out (the frame its reader rendered) queues the seed itself
	seed := xsp_text_frame_bytes('event', 0, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	fs_fan_out_seeded_locked(mut srv, [101, 102], value, 'coord/f', seed)
	assert c1.oq[0].data == seed.data && c2.oq[0].data == seed.data
	a := c1.out_pop() or { panic('no frame') }
	assert a == xsp_text_frame_bytes('event', 101, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	assert seed[9] == 0, 'the frame every subscriber holds was written into'
}

fn test_a_writer_writes_each_frames_stream_id_into_its_own_copy() {
	value := bus_str('a value')
	evf := xsp_text_frame_bytes('event', 0, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	reply := xsp_text_frame_bytes('reply', 9, bus_str('r')) or { panic('encode') }
	keep := evf.clone()
	mut buf := []u8{}
	// one frame sent as it is: the frame itself, no copy
	one := fs_writer_image([reply], [i64(-1)], mut buf)
	assert one.data == reply.data
	// one stamped frame: a copy with the stream id
	st := fs_writer_image([evf], [i64(7)], mut buf)
	assert st.data != evf.data
	assert st == xsp_text_frame_bytes('event', 7, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	// several, in order, each with its own id; an unstamped frame between them as it is
	img := fs_writer_image([evf, reply, evf], [i64(300), -1, (i64(1) << 40) + 5], mut buf).clone()
	mut want := xsp_text_frame_bytes('event', 300, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	want << reply
	want << xsp_text_frame_bytes('event', (i64(1) << 40) + 5, fs_event_payload('coord/f', 0, value)) or {
		panic('encode')
	}
	assert img == want
	assert evf == keep, 'the frame every subscriber holds was written into'
}
