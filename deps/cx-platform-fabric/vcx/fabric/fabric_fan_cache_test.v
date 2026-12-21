module fabric

import code { bus_str, xsp_text_frame_bytes }
import sync

// cx-platform-fabric#11 (the latest-wins burst, 10,000 small emits: 36 ms
// against NATS core's 3.3, box-p r9x): every emit's fan-out made a frame cache
// — a map, and a key string for the frame its reader had already rendered —
// under srv.mu, to look that one frame up again for each subscriber. A
// fan-out makes the cache at the first subscriber that needs another frame
// (another label, a drop count), and none when every subscriber takes the
// seed.

fn fc_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	for k in 1 .. 3 {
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

fn fc_pop(mut srv FabricServer, conn int) string {
	mut c := srv.conns[conn] or { panic('no connection') }
	b := c.out_pop() or { panic('connection ${conn} was sent nothing') }
	return b.bytestr()
}

fn test_a_fan_out_whose_subscribers_all_take_the_seed_makes_no_frame_cache() {
	mut srv := fc_server()
	value := bus_str('a value')
	seed := xsp_text_frame_bytes('event', 0, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	fs_fan_out_seeded_locked(mut srv, [101, 102], value, 'coord/f', seed)
	assert srv.fan_caches == 0, 'a frame cache was made for the seed alone'
	for k in 1 .. 3 {
		want := xsp_text_frame_bytes('event', 100 + k, fs_event_payload('coord/f', 0, value)) or {
			panic('encode')
		}
		assert fc_pop(mut srv, k) == want.bytestr()
	}
	// a subscriber with a drop count takes its own frame: one cache, and the
	// other subscriber still the seed
	mut s2 := srv.subs[102] or { panic('no sub') }
	s2.dropped = 3
	fs_fan_out_seeded_locked(mut srv, [101, 102], value, 'coord/f', seed)
	assert srv.fan_caches == 1
	w1 := xsp_text_frame_bytes('event', 101, fs_event_payload('coord/f', 0, value)) or { panic('encode') }
	w2 := xsp_text_frame_bytes('event', 102, fs_event_payload('coord/f', 3, value)) or { panic('encode') }
	assert fc_pop(mut srv, 1) == w1.bytestr()
	assert fc_pop(mut srv, 2) == w2.bytestr()
	// no seed (the general path's fan-out): one cache an emit, as before
	s2.dropped = 0
	fs_fan_out_locked(mut srv, [101, 102], value)
	assert srv.fan_caches == 2
	assert fc_pop(mut srv, 1) == w1.bytestr()
	// a fan-out to nobody makes none
	fs_fan_out_locked(mut srv, []int{}, value)
	assert srv.fan_caches == 2
}
