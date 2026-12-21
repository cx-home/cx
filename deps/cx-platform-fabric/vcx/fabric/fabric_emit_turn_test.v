module fabric

import cx
import code { bus_null, bus_str, is_err_value, render_canonical, xsp_frame_octets, xsp_text_frame_bytes }
import store
import sync

// cx-platform-fabric#11 (the rate row with ten publishers: 305k events/s
// against NATS core's 361k with batched emit turns, ten readers 72 % of
// their time waiting for srv.mu, box-p r3x / p1): a scanned emit's turn
// worked out again, under the lock, what only a subscription's coming or
// going changes — the grant, the channel key, the mount, the channel's
// subscribers (a walk of every subscription) and each one's connection. Its
// connection keeps them from one emit to the next on the channel
// (fs_emit_targets_locked, FsConn.em_*), good until a subscription comes or
// goes (FabricServer.subs_gen). What an emit sends, to whom and in what
// order is the general path's.

fn et_server(name string) &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.cfg.grants['did:key:pub'] = [FabricGrant{
		action: 'publish'
		scope:  '*'
	}, FabricGrant{
		action: 'observe'
		scope:  '*'
	}]
	srv.cfg.grants['did:key:reader'] = [FabricGrant{
		action: 'observe'
		scope:  '*'
	}]
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://${name}'), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	assert !is_err_value(jn), render_canonical(jn)
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	srv.mounts['t'] = &FsMount{
		name:         'main'
		tenant:       't'
		journal_elem: jn
		fab_elem:     fb
		store_url:    'mem://${name}'
	}
	for k in 1 .. 7 {
		srv.conns[k] = &FsConn{
			id:          k
			open:        true
			established: true
			principal:   if k == 6 { 'did:key:reader' } else { 'did:key:pub' }
			tenant:      't'
		}
	}
	return srv
}

fn et_conn(srv &FabricServer, k int) &FsConn {
	return srv.conns[k] or { panic('no connection ${k}') }
}

fn et_req(text string) cx.Element {
	doc := cx.parse(text) or { panic(err) }
	return *doc.elements[0].element()
}

// the frames queued for connection k, taken off its queue
fn et_out(mut srv FabricServer, k int) [][]u8 {
	mut c := srv.conns[k] or { return [][]u8{} }
	mut out := [][]u8{}
	for {
		out << c.out_pop() or { break }
	}
	return out
}

// subscribe connection k to `label`; the subscription's id
fn et_subscribe(mut srv FabricServer, k int, label string, more string) int {
	mut c := et_conn(srv, k)
	fs_subscribe_transient_locked(mut srv, mut c, 9, et_req('[subscribe channel="${label}"${more} [pattern "m"]]'))
	got := et_out(mut srv, k)
	assert got.len == 1, 'subscribe on ${k} answered ${got.len} frames'
	assert got[0][1] == 3, 'subscribe on ${k} refused: ${got[0][17..].bytestr()}'
	return srv.next_sub
}

fn et_pre(stream int, label string, i int) FsPre {
	raw := xsp_frame_octets(1, u64(stream), '', false, false, '[emit channel="${label}" [value [m i="${i}"]]]'.bytes()) or {
		panic(err)
	}
	pre := fs_pre_scan_emit(raw, render_canonical(bus_null()))
	assert pre.scanned
	return pre
}

fn et_event(sid int, label string, i int) []u8 {
	v := et_req('[m i="${i}"]')
	return xsp_text_frame_bytes('event', sid, fs_event_payload(label, 0, cx.mk_element(v))) or {
		panic('encode')
	}
}

fn test_an_emit_lists_its_channels_subscribers_once() {
	mut srv := et_server('et-once')
	s2 := et_subscribe(mut srv, 2, 'bench/s', '')
	s3 := et_subscribe(mut srv, 3, 'bench/s', '')
	s4 := et_subscribe(mut srv, 4, 'bench/s', '')
	et_subscribe(mut srv, 5, 'bench/other', '')
	mut p := et_conn(srv, 1)
	for i in 0 .. 100 {
		fs_emit_scanned_locked(mut srv, mut p, et_pre(1000 + i, 'bench/s', i))
	}
	assert srv.target_lists == 1, '${srv.target_lists} lists for 100 emits'
	// every subscriber of the channel has every event, in order, the frame the general path sends it; the
	// publisher has its replies; the other channel's subscriber nothing
	for k, sid in {
		2: s2
		3: s3
		4: s4
	} {
		got := et_out(mut srv, k)
		assert got.len == 100, 'connection ${k}: ${got.len} frames'
		for i in 0 .. 100 {
			assert got[i] == et_event(sid, 'bench/s', i), 'connection ${k} event ${i}'
		}
	}
	replies := et_out(mut srv, 1)
	assert replies.len == 100
	for i in 0 .. 100 {
		assert replies[i] == et_pre(1000 + i, 'bench/s', i).reply
	}
	assert et_out(mut srv, 5).len == 0
	// the channel's latest value is the last one
	mount := srv.mounts['t'] or { panic('no mount') }
	latest := fabric_read([mount.fab_elem, bus_str('t/bench/s')])
	assert render_canonical(latest) == "[m i='99']", render_canonical(latest)
}

fn test_a_subscription_that_comes_or_goes_is_seen_by_the_next_emit() {
	mut srv := et_server('et-gen')
	s2 := et_subscribe(mut srv, 2, 'bench/s', '')
	s3 := et_subscribe(mut srv, 3, 'bench/s', '')
	mut p := et_conn(srv, 1)
	fs_emit_scanned_locked(mut srv, mut p, et_pre(1, 'bench/s', 0))
	assert et_out(mut srv, 2) == [et_event(s2, 'bench/s', 0)]
	assert et_out(mut srv, 3) == [et_event(s3, 'bench/s', 0)]
	// an unsubscribe: the next emit sends it nothing
	mut c3 := et_conn(srv, 3)
	fs_unsubscribe_locked(mut srv, mut c3, 8, et_req('[unsubscribe sub=${s3}]'))
	assert et_out(mut srv, 3).len == 1 // its reply
	fs_emit_scanned_locked(mut srv, mut p, et_pre(2, 'bench/s', 1))
	assert et_out(mut srv, 2) == [et_event(s2, 'bench/s', 1)]
	assert et_out(mut srv, 3).len == 0
	// a subscribe: the next emit reaches it, after the ones before it
	s4 := et_subscribe(mut srv, 4, 'bench/s', '')
	fs_emit_scanned_locked(mut srv, mut p, et_pre(3, 'bench/s', 2))
	assert et_out(mut srv, 2) == [et_event(s2, 'bench/s', 2)]
	assert et_out(mut srv, 4) == [et_event(s4, 'bench/s', 2)]
	// a subscriber's connection ends: the next emit passes it over
	fs_close_conn_locked(mut srv, 2)
	fs_emit_scanned_locked(mut srv, mut p, et_pre(4, 'bench/s', 3))
	assert et_out(mut srv, 4) == [et_event(s4, 'bench/s', 3)]
	// an emit on another channel, then back: each lists its own
	s5 := et_subscribe(mut srv, 5, 'bench/other', '')
	fs_emit_scanned_locked(mut srv, mut p, et_pre(5, 'bench/other', 4))
	assert et_out(mut srv, 5) == [et_event(s5, 'bench/other', 4)]
	assert et_out(mut srv, 4).len == 0
	fs_emit_scanned_locked(mut srv, mut p, et_pre(6, 'bench/s', 5))
	assert et_out(mut srv, 4) == [et_event(s4, 'bench/s', 5)]
	assert et_out(mut srv, 5).len == 0
	assert et_out(mut srv, 1).len == 6
}

fn test_an_emit_without_the_grant_is_refused_every_time() {
	mut srv := et_server('et-deny')
	s2 := et_subscribe(mut srv, 2, 'bench/s', '')
	mut r := et_conn(srv, 6)
	for i in 0 .. 3 {
		fs_emit_scanned_locked(mut srv, mut r, et_pre(10 + i, 'bench/s', i))
	}
	got := et_out(mut srv, 6)
	assert got.len == 3
	for f in got {
		assert f[1] == 7 && f[17..].bytestr().contains('E_FABRIC_DENIED'), f[17..].bytestr()
	}
	assert et_out(mut srv, 2).len == 0
	_ = s2
}

fn test_a_pattern_and_a_window_are_asked_every_emit() {
	mut srv := et_server('et-pat')
	// a subscription whose pattern takes another topic, and a windowed one with one credit
	mut c2 := et_conn(srv, 2)
	fs_subscribe_transient_locked(mut srv, mut c2, 9, et_req('[subscribe channel="bench/s" [pattern "other"]]'))
	assert et_out(mut srv, 2).len == 1
	s3 := et_subscribe(mut srv, 3, 'bench/s', ' window=1')
	mut p := et_conn(srv, 1)
	for i in 0 .. 4 {
		fs_emit_scanned_locked(mut srv, mut p, et_pre(20 + i, 'bench/s', i))
	}
	assert et_out(mut srv, 2).len == 0
	// the windowed one took the first event on its credit and holds the newest of the rest, two dropped
	assert et_out(mut srv, 3) == [et_event(s3, 'bench/s', 0)]
	s := srv.subs[s3] or { panic('no subscription') }
	assert s.dropped == 2
	held := fs_sub_held(s) or { panic('nothing held') }
	assert render_canonical(held) == "[m i='3']"
	assert srv.target_lists == 1
}
