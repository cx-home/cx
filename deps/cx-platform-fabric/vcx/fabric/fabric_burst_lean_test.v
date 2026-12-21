module fabric

import cx
import code { NetHandle, bus_null, bus_str, is_err_value, render_canonical, xsp_frame_octets, xsp_text_frame_bytes }
import net
import store
import sync

// cx-platform-fabric#11 (the latest-wins row: a 10,000-event burst answered
// in 10 ms against NATS core's 2-3, ~1 us an emit on the publisher's reader,
// box-p r3x): what a burst's emit still paid, each a few tens of
// nanoseconds and an allocation the collector answers for —
//   - a copy of the frame out of the read buffer before the scan read it
//     (the scan keeps nothing of the frame: fs_read_frame_view);
//   - the event frame built twice, the payload and then the frame around it
//     (fs_pre_scan_emit writes the payload behind the frame's header);
//   - its reply queued on the publisher's connection by itself, two array
//     pushes under the queue's lock an emit (a batch's replies are one array,
//     one push: fs_emit_batch_locked);
//   - queue arrays that grew from nothing after every take of the writer's
//     (it gives the arrays it took back: fs_writer_give_back).

fn bl_server(name string) &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.cfg.grants['did:key:pub'] = [FabricGrant{
		action: 'publish'
		scope:  'bench/s'
	}, FabricGrant{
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
	for k in 1 .. 4 {
		srv.conns[k] = &FsConn{
			id:          k
			open:        true
			established: true
			principal:   'did:key:pub'
			tenant:      't'
		}
	}
	return srv
}

fn bl_raw(stream int, label string, i int) []u8 {
	return xsp_frame_octets(1, u64(stream), '', false, false, '[emit channel="${label}" [value [m i="${i}"]]]'.bytes()) or {
		panic(err)
	}
}

fn bl_pre(stream int, label string, i int) FsPre {
	pre := fs_pre_scan_emit(bl_raw(stream, label, i), render_canonical(bus_null()))
	assert pre.scanned
	return pre
}

fn bl_out(mut srv FabricServer, k int) [][]u8 {
	mut c := srv.conns[k] or { return [][]u8{} }
	mut out := [][]u8{}
	for {
		out << c.out_pop() or { break }
	}
	return out
}

fn bl_join(fs [][]u8) []u8 {
	mut b := []u8{}
	for f in fs {
		b << f
	}
	return b
}

fn test_a_batchs_replies_are_one_push() {
	mut srv := bl_server('bl-acc')
	mut p := srv.conns[1] or { panic('no connection') }
	mut batch := []FsPre{}
	mut want := []u8{}
	for i in 0 .. 20 {
		pre := bl_pre(100 + i, 'bench/s', i)
		batch << pre
		want << pre.reply
	}
	fs_emit_batch_locked(mut srv, mut p, mut batch)
	assert p.oq.len == 1, '${p.oq.len} pushes for a batch of 20 replies'
	assert bl_join(bl_out(mut srv, 1)) == want
	assert isnil(srv.racc_conn) && srv.racc.len == 0
}

fn test_a_batchs_replies_keep_their_place_among_the_connections_other_frames() {
	mut srv := bl_server('bl-order')
	mut p := srv.conns[1] or { panic('no connection') }
	// the publisher subscribes to its own channel: reply, event, reply, event …; an emit it holds no grant
	// for is refused in its place
	doc := cx.parse('[subscribe channel="bench/s" [pattern "m"]]') or { panic(err) }
	fs_subscribe_transient_locked(mut srv, mut p, 9, *doc.elements[0].element())
	sub_reply := bl_out(mut srv, 1)
	assert sub_reply.len == 1 && sub_reply[0][1] == 3
	sid := srv.next_sub
	mut batch := []FsPre{}
	mut want := []u8{}
	for i in 0 .. 6 {
		label := if i == 3 { 'bench/none' } else { 'bench/s' }
		pre := bl_pre(100 + i, label, i)
		batch << pre
		if i == 3 {
			continue
		}
		want << pre.reply
		mut ev := pre.ev_frame.clone()
		fs_stamp_stream(mut ev, 0, i64(sid))
		want << ev
	}
	fs_emit_batch_locked(mut srv, mut p, mut batch)
	got := bl_out(mut srv, 1)
	// the refusal stands between event 2 and reply 4
	mut flat := []u8{}
	mut refusals := 0
	for f in got {
		if f.len > 17 && f[1] == 7 {
			refusals++
			assert f[17..].bytestr().contains('E_FABRIC_DENIED')
			pre2 := bl_pre(102, 'bench/s', 2)
			mut ev2 := pre2.ev_frame.clone()
			fs_stamp_stream(mut ev2, 0, i64(sid))
			assert flat.len >= ev2.len && flat[flat.len - ev2.len..] == ev2, 'the refusal is not after event 2'
			continue
		}
		flat << f
	}
	assert refusals == 1
	assert flat == want
}

fn test_a_reader_scans_a_frame_where_it_was_read() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	mut c := &FsConn{
		id:     1
		open:   true
		handle: &NetHandle{
			kind:             'socket'
			transport:        'tcp'
			is_open:          true
			conn:             side
			read_deadline_ms: 2000
		}
	}
	mut sent := []u8{}
	for i in 0 .. 3 {
		sent << bl_raw(7 + i, 'bench/s', i)
	}
	client.write(sent) or { panic(err) }
	for i in 0 .. 3 {
		st, got := fs_read_frame_view(mut c, 16777216)
		assert st == .frame
		assert got == bl_raw(7 + i, 'bench/s', i)
		// the frame is the read buffer's own octets, not a copy
		lo := u64(c.handle.rbuf.data)
		at := u64(got.data)
		assert at >= lo && at < lo + u64(c.handle.rbuf.cap), 'frame ${i} was copied out of the read buffer'
		// and the scan keeps nothing of it: its answer stands when the octets are gone
		pre := fs_pre_scan_emit(got, render_canonical(bus_null()))
		unsafe { vmemset(got.data, 0x58, got.len) }
		want := bl_pre(7 + i, 'bench/s', i)
		assert pre.scanned && pre.ev_frame == want.ev_frame && pre.reply == want.reply && pre.ev_label == 'bench/s'
		assert render_canonical(fs_pre_value(pre) or { panic('no value') }) == "[m i='${i}']"
	}
	// fs_read_frame still answers a frame of the caller's own
	client.write(bl_raw(50, 'bench/s', 9)) or { panic(err) }
	st, own := fs_read_frame(mut c, 16777216)
	assert st == .frame && own == bl_raw(50, 'bench/s', 9)
	lo := u64(c.handle.rbuf.data)
	assert u64(own.data) < lo || u64(own.data) >= lo + u64(c.handle.rbuf.cap)
}

fn test_the_event_frame_is_built_once() {
	raw := xsp_frame_octets(1, 5, '', false, false, '[emit channel="bench/s" [value [m i="1" p="${'x'.repeat(1024)}"]]]'.bytes()) or {
		panic(err)
	}
	pre := fs_pre_scan_emit(raw, render_canonical(bus_null()))
	assert pre.scanned
	doc := cx.parse('[m i="1" p="${'x'.repeat(1024)}"]') or { panic(err) }
	want := xsp_text_frame_bytes('event', 0, fs_event_payload('bench/s', 0, doc.elements[0])) or {
		panic('encode')
	}
	assert pre.ev_frame == want
	// one array of about the frame's size: the payload was not written to a buffer of its own first
	assert pre.ev_frame.cap <= raw.len + 64, 'cap ${pre.ev_frame.cap} for a frame of ${pre.ev_frame.len}'
}

fn test_a_writer_gives_its_queue_arrays_back() {
	mut srv := bl_server('bl-back')
	mut c := srv.conns[2] or { panic('no connection') }
	for k in 0 .. 9 {
		fs_send_conn_locked(mut srv, mut c, []u8{len: 10, init: u8(k)}, i64(k))
	}
	mut held, mut sids := fs_writer_take(mut c)
	assert held.len == 9 && c.oq.len == 0
	q := voidptr(held.data)
	s := voidptr(sids.data)
	fs_writer_give_back(mut c, mut held, mut sids)
	// the next frames stand in the arrays the writer took, and nothing of the frames it wrote is kept
	fs_send_conn_locked(mut srv, mut c, []u8{len: 10, init: 0x41}, 3)
	assert voidptr(c.oq.data) == q && voidptr(c.oq_sid.data) == s
	assert c.oq.len == 1 && c.oq_sid == [i64(3)]
	unsafe {
		for k in 1 .. 9 {
			slot := &[]u8(&u8(c.oq.data) + usize(k) * sizeof([]u8))
			assert slot.data == nil, 'slot ${k} still holds a frame the writer wrote'
		}
	}
	// arrays that held a backlog are let go
	for k in 0 .. fs_oq_keep + 50 {
		fs_send_conn_locked(mut srv, mut c, []u8{len: 4, init: u8(k)}, -1)
	}
	mut big, mut bsids := fs_writer_take(mut c)
	assert big.len == fs_oq_keep + 51
	fs_writer_give_back(mut c, mut big, mut bsids)
	fs_send_conn_locked(mut srv, mut c, []u8{len: 4}, -1)
	assert c.oq.cap <= fs_oq_keep
}
