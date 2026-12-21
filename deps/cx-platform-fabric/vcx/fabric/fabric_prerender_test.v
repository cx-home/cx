module fabric

import cx
import code { bus_attr, bus_null, bus_str }
import sync

// cx-platform-fabric#11 (ten publishers 31k events/s against NATS core's
// 320k, box-p r9x): every emit's event frame (render_canonical of the
// channel-value element, ~12 % of the publisher's reader thread) and its null
// reply were rendered under srv.mu, the lock all ten publishers' turns take
// in turn. The reader renders both from the request it parsed before the
// lock (fs_pre_parse: FsPre.ev_label / ev_frame / reply), and the emit's
// fan-out starts from that frame (fs_fan_out_seeded_locked).

fn pr_frame(text string) cx.Element {
	return cx.Element{
		name:  'frame'
		attrs: [bus_attr('type', 'request'), bus_attr('stream', '9')]
		items: [
			cx.mk_element(cx.Element{
				name:  'payload'
				items: [bus_str(text)]
			}),
		]
	}
}

fn test_the_reader_renders_an_emits_event_frame_and_reply_before_the_lock() {
	p := fs_pre_parse(pr_frame('[emit channel="coord/f" [value [m i="3"]]]'))
	assert p.done && p.ok
	assert p.ev_label == 'coord/f'
	req := p.doc.elements[0].element()
	mut value := bus_null()
	for it in req.items {
		if it.is_element() && it.element().name == 'value' {
			value = it.element().items[0]
		}
	}
	mut fc := FsFrameCache{
		val: FsVal{
			has:  true
			node: value
		}
	}
	want := fc.frame('coord/f', 0, 0) or { panic('no frame') }
	assert p.ev_frame == want, 'the event frame is the one the fan-out encodes'
	reply := fs_text_frame_bytes('reply', 9, bus_null()) or { panic('no reply') }
	assert p.reply == reply, 'the null reply on the request stream'
	// any other verb, or an emit with no value, renders nothing
	q := fs_pre_parse(pr_frame('[read channel="coord/f"]'))
	assert q.ok && q.ev_frame.len == 0 && q.reply.len == 0
	r := fs_pre_parse(pr_frame('[emit channel="coord/f"]'))
	assert r.ok && r.ev_frame.len == 0 && r.reply.len == 0
}

// pr_server — a publisher-less server: connection 1 holds the undeclared
// transient subscription 7 on 't/coord/f'
fn pr_server() &FabricServer {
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
	}
	return srv
}

fn pr_frames(mut srv FabricServer) []string {
	mut c := srv.conns[1] or { panic('no connection') }
	mut out := []string{}
	for {
		b := c.out_pop() or { break }
		out << b.bytestr()
	}
	return out
}

fn test_the_fan_out_starts_from_the_frame_the_reader_rendered() {
	mut srv := pr_server()
	// a frame the fan-out could not have encoded itself: it is sent as
	// handed, with the subscriber's stream id
	seed := []u8{len: 24, init: u8(0x41)}
	fs_fan_out_seeded_locked(mut srv, [7], bus_str('v'), 'coord/f', seed)
	got := pr_frames(mut srv)
	assert got.len == 1
	assert got[0][10..] == seed.bytestr()[10..], 'the seeded frame: ${got[0]}'
	// a label the frame was not rendered for is encoded as before
	fs_fan_out_seeded_locked(mut srv, [7], bus_str('v'), 'other', seed)
	again := pr_frames(mut srv)
	assert again.len == 1 && again[0].contains('coord/f') && again[0].contains('v')
}
