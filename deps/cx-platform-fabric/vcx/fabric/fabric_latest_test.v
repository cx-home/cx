module fabric

import code { bus_str }
import sync

// cx-platform-fabric#11 (fabric.md §12, the transient plane: latest-wins per
// stream, drop-oldest inherent): a windowed transient subscription at zero
// credits holds the newest value it missed — each newer value replaces it
// and counts the one it replaced as dropped — and its next credit delivers
// the held value first. A credit-paused subscription dropped every value
// while paused, so a slow subscriber never received the stream's latest
// value: the transient rows' 10,000-event burst left the slow subscriber
// (window=1, a credit every 10 ms) at event 9,981 / 9,993 / 9,729 of 9,999
// in every run (store-epic-2-50 / -52).

fn lt_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
	}
	srv.subs[7] = &FsSub{
		id:      7
		conn_id: 1
		channel: 't/coord/f'
		label:   'coord/f'
		active:  true
		window:  1
		credits: 1
	}
	return srv
}

// lt_frames — the event frames queued on connection 1, as text
fn lt_frames(mut srv FabricServer) []string {
	mut c := srv.conns[1] or { panic('no connection') }
	mut out := []string{}
	for {
		b := c.out_pop() or { break }
		out << b.bytestr()
	}
	return out
}

fn test_a_credit_paused_transient_subscription_is_sent_the_latest_value_at_its_next_credit() {
	mut srv := lt_server()
	for i in 1 .. 4 {
		fs_fan_out_locked(mut srv, [7], bus_str('value-${i}'))
	}
	a := lt_frames(mut srv)
	assert a.len == 1 && a[0].contains('value-1') && !a[0].contains('dropped='), 'the one credit: ${a}'
	// value-2 was held, then replaced by value-3 (one drop)
	fs_credit_locked(mut srv, 7, 1)
	b := lt_frames(mut srv)
	assert b.len == 1 && b[0].contains('value-3') && b[0].contains('dropped=1'), 'the credit delivers the latest: ${b}'
	// no credit left: value-4 is held, nothing is sent
	fs_fan_out_locked(mut srv, [7], bus_str('value-4'))
	assert lt_frames(mut srv).len == 0
	fs_credit_locked(mut srv, 7, 2)
	c := lt_frames(mut srv)
	assert c.len == 1 && c[0].contains('value-4') && c[0].contains('dropped=1'), 'the held value-4: ${c}'
	// a credit with nothing held sends nothing
	fs_credit_locked(mut srv, 7, 1)
	assert lt_frames(mut srv).len == 0, 'a value was sent twice'
	// with credit in hand an emit goes out at once, the drop count as it stands
	fs_fan_out_locked(mut srv, [7], bus_str('value-5'))
	d := lt_frames(mut srv)
	assert d.len == 1 && d[0].contains('value-5') && d[0].contains('dropped=1')
}

fn test_an_undeclared_transient_subscription_is_sent_every_value() {
	mut srv := lt_server()
	mut s := srv.subs[7] or { panic('no sub') }
	s.window = 0
	s.credits = 0
	for i in 1 .. 4 {
		fs_fan_out_locked(mut srv, [7], bus_str('value-${i}'))
	}
	got := lt_frames(mut srv)
	assert got.len == 3 && got[2].contains('value-3') && !got.any(it.contains('dropped='))
}
