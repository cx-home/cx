module fabric

import cx
import code { bus_empty, bus_null, bus_str, is_err_value, render_canonical, xsp_decode_at, xsp_frame_octets, xsp_text_frame_bytes }
import store
import sync

// cx-platform-fabric#11 (the peak resident set under ten publishers: 60 MB
// against NATS core's 40, box-p r3x; a vmmap of the daemon in the row reads
// 45 MB of dirty collector heap over 8 MB marked — the 43 ms burst allocates
// faster than its three or four collections reclaim, so the row's resident
// set is what the row allocates): a scanned emit made a node tree of its
// value — a string of the payload's length, two arrays, an element — beside
// the event frame that already holds the value's canonical text, to keep it
// as the channel's latest value, to ask a subscription's pattern its head
// name, and to hold it for a windowed subscription out of credit. Nobody
// reads most of them. The scan makes no node: the value is its text in the
// event frame (FsPre.val_at / val_len, its head name val_head); the
// channel's latest value is kept as that text and made a node at a read
// (FabLatest); a pattern is asked of the head name; a held value is held as
// its text and its frame at a drop count is cut from the frame at none.
// What every party receives is the general path's, octet for octet.

fn lz_server(name string) &FabricServer {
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

fn lz_conn(srv &FabricServer, k int) &FsConn {
	return srv.conns[k] or { panic('no connection ${k}') }
}

fn lz_req(text string) cx.Element {
	doc := cx.parse(text) or { panic(err) }
	return *doc.elements[0].element()
}

// the frames queued for connection k, taken off its queue
fn lz_out(mut srv FabricServer, k int) [][]u8 {
	mut c := srv.conns[k] or { return [][]u8{} }
	mut out := [][]u8{}
	for {
		out << c.out_pop() or { break }
	}
	return out
}

// subscribe connection k to `label`; the subscription's id
fn lz_subscribe(mut srv FabricServer, k int, label string, more string) int {
	mut c := lz_conn(srv, k)
	fs_subscribe_transient_locked(mut srv, mut c, 9, lz_req('[subscribe channel="${label}"${more} [pattern "m"]]'))
	got := lz_out(mut srv, k)
	assert got.len == 1, 'subscribe on ${k} answered ${got.len} frames'
	assert got[0][1] == 3, 'subscribe on ${k} refused: ${got[0][17..].bytestr()}'
	return srv.next_sub
}

fn lz_raw(stream int, text string) []u8 {
	return xsp_frame_octets(1, u64(stream), '', false, false, text.bytes()) or { panic(err) }
}

fn lz_pre(stream int, label string, i int) FsPre {
	pre := fs_pre_scan_emit(lz_raw(stream, '[emit channel="${label}" [value [m i="${i}" p="${'x'.repeat(40)}"]]]'),
		render_canonical(bus_null()))
	assert pre.scanned
	return pre
}

fn lz_event(sid int, label string, dropped i64, i int) []u8 {
	v := lz_req('[m i="${i}" p="${'x'.repeat(40)}"]')
	return xsp_text_frame_bytes('event', sid, fs_event_payload(label, dropped, cx.mk_element(v))) or {
		panic('encode')
	}
}

fn test_the_scanned_value_is_its_text_in_the_event_frame() {
	for text in ['[m i="7"]', '[m i="7" p="a b" q=\'true\' r="x-y_z"]', '[m [a x="1"] [b [c y="zz"]]]',
		'[order-placed id="42" [line sku="a/b" n="3"]]', '[m p="${'x'.repeat(1024)}"]', '[m e=""]'] {
		raw := lz_raw(9, '[emit channel="bench/s" [value ${text}]]')
		p := fs_pre_scan_emit(raw, render_canonical(bus_null()))
		assert p.scanned, text
		node := xsp_decode_at(raw, 0)
		g := fs_pre_parse(*node.element())
		assert g.done && g.ok
		gv := fs_emit_value(g.doc.elements[0].element()) or { panic('no value') }
		// the span is the value's canonical text, and reads back as the general path's value
		assert p.ev_frame[p.val_at..p.val_at + p.val_len].bytestr() == render_canonical(gv), text
		assert p.val_head == gv.element().name
		pv := fs_pre_value(p) or { panic('no value of ${text}') }
		pb := cx.codec_emit_bytes_node('ast', pv) or { panic(err) }
		gb := cx.codec_emit_bytes_node('ast', gv) or { panic(err) }
		assert pb == gb, text
	}
}

fn test_an_emit_nobody_reads_back_makes_no_node() {
	mut srv := lz_server('lz-none')
	s2 := lz_subscribe(mut srv, 2, 'bench/s', '')
	s3 := lz_subscribe(mut srv, 3, 'bench/s', '')
	mut p := lz_conn(srv, 1)
	for i in 0 .. 100 {
		fs_emit_scanned_locked(mut srv, mut p, lz_pre(1000 + i, 'bench/s', i))
	}
	assert srv.value_parses == 0, '${srv.value_parses} values made nodes'
	for k, sid in {
		2: s2
		3: s3
	} {
		got := lz_out(mut srv, k)
		assert got.len == 100
		for i in 0 .. 100 {
			assert got[i] == lz_event(sid, 'bench/s', 0, i), 'connection ${k} event ${i}'
		}
	}
	// the latest value is made a node at its first read, once
	mount := srv.mounts['t'] or { panic('no mount') }
	mut f := fabric_open_state(mount.fab_elem) or { panic('no fabric') }
	assert f.latest_reads == 0
	for _ in 0 .. 3 {
		latest := fabric_read([mount.fab_elem, bus_str('t/bench/s')])
		assert render_canonical(latest) == "[m i='99' p=${'x'.repeat(40)}]", render_canonical(latest)
	}
	assert f.latest_reads == 1
	// a channel nobody published reads empty; a later emit is the latest again
	assert render_canonical(fabric_read([mount.fab_elem, bus_str('t/bench/none')])) == render_canonical(bus_empty())
	fs_emit_scanned_locked(mut srv, mut p, lz_pre(2000, 'bench/s', 100))
	assert render_canonical(fabric_read([mount.fab_elem, bus_str('t/bench/s')])).starts_with("[m i='100'")
	// an emit on the general path after a scanned one is the latest, and the other way round
	fs_emit_locked(mut srv, mut p, 2001, lz_req('[emit channel="bench/s" [value [m i="g"]]]'))
	assert render_canonical(fabric_read([mount.fab_elem, bus_str('t/bench/s')])) == '[m i=g]'
	fs_emit_scanned_locked(mut srv, mut p, lz_pre(2002, 'bench/s', 102))
	assert render_canonical(fabric_read([mount.fab_elem, bus_str('t/bench/s')])).starts_with("[m i='102'")
	// a closed fabric holds no latest value
	fabric_close([mount.fab_elem])
	assert !fab_latest_has(f, 't/bench/s')
}

fn test_a_pattern_is_asked_of_the_head_name() {
	mut srv := lz_server('lz-pat')
	mut subs := map[int]int{}
	for k, pat in {
		2: '"m"'
		3: '"other"'
		4: ':m'
		5: ':other'
	} {
		mut c := lz_conn(srv, k)
		fs_subscribe_transient_locked(mut srv, mut c, 9, lz_req('[subscribe channel="bench/s" [pattern ${pat}]]'))
		got := lz_out(mut srv, k)
		assert got.len == 1 && got[0][1] == 3, got[0][17..].bytestr()
		subs[k] = srv.next_sub
	}
	mut p := lz_conn(srv, 1)
	for i in 0 .. 5 {
		fs_emit_scanned_locked(mut srv, mut p, lz_pre(30 + i, 'bench/s', i))
	}
	assert srv.value_parses == 0
	for k in [2, 4] {
		got := lz_out(mut srv, k)
		assert got.len == 5, 'connection ${k}: ${got.len}'
		assert got[4] == lz_event(subs[k], 'bench/s', 0, 4)
	}
	assert lz_out(mut srv, 3).len == 0
	assert lz_out(mut srv, 5).len == 0
	// the general path gives the same four subscriptions the same answer
	fs_emit_locked(mut srv, mut p, 40, lz_req('[emit channel="bench/s" [value [m i="9"]]]'))
	assert lz_out(mut srv, 2).len == 1 && lz_out(mut srv, 4).len == 1
	assert lz_out(mut srv, 3).len == 0 && lz_out(mut srv, 5).len == 0
}

fn test_a_held_value_is_held_as_its_text() {
	mut srv := lz_server('lz-held')
	s3 := lz_subscribe(mut srv, 3, 'bench/s', ' window=1')
	mut p := lz_conn(srv, 1)
	for i in 0 .. 4 {
		fs_emit_scanned_locked(mut srv, mut p, lz_pre(20 + i, 'bench/s', i))
	}
	assert lz_out(mut srv, 3) == [lz_event(s3, 'bench/s', 0, 0)]
	mut s := srv.subs[s3] or { panic('no subscription') }
	assert s.dropped == 2
	assert fs_sub_holds(s)
	held := fs_sub_held(s) or { panic('nothing held') }
	assert render_canonical(held).starts_with("[m i='3'")
	assert srv.value_parses == 0
	// its next credit sends the held value with the drop count: the general path's frame
	fs_credit_locked(mut srv, s3, 1)
	assert lz_out(mut srv, 3) == [lz_event(s3, 'bench/s', 2, 3)]
	assert !fs_sub_holds(s)
	assert srv.value_parses == 0
	// a credit in hand: the next event rides with the drop count, cut from its frame
	fs_credit_locked(mut srv, s3, 1)
	fs_emit_scanned_locked(mut srv, mut p, lz_pre(30, 'bench/s', 4))
	assert lz_out(mut srv, 3) == [lz_event(s3, 'bench/s', 2, 4)]
	assert srv.value_parses == 0
	// held with no drop before it: sent as the frame it was scanned to
	mut srv2 := lz_server('lz-held2')
	t3 := lz_subscribe(mut srv2, 3, 'bench/s', ' window=1')
	mut p2 := lz_conn(srv2, 1)
	fs_emit_scanned_locked(mut srv2, mut p2, lz_pre(1, 'bench/s', 0))
	fs_emit_scanned_locked(mut srv2, mut p2, lz_pre(2, 'bench/s', 1))
	assert lz_out(mut srv2, 3) == [lz_event(t3, 'bench/s', 0, 0)]
	fs_credit_locked(mut srv2, t3, 1)
	assert lz_out(mut srv2, 3) == [lz_event(t3, 'bench/s', 0, 1)]
	assert srv2.value_parses == 0
	// a node held (the general path's emit) replaces a text held, and is sent
	fs_emit_scanned_locked(mut srv2, mut p2, lz_pre(3, 'bench/s', 2))
	fs_emit_locked(mut srv2, mut p2, 4, lz_req('[emit channel="bench/s" [value [m i="g"]]]'))
	mut s2 := srv2.subs[t3] or { panic('no subscription') }
	assert s2.dropped == 1
	fs_credit_locked(mut srv2, t3, 1)
	got := lz_out(mut srv2, 3)
	assert got.len == 1 && got[0][17..].bytestr() == "[channel-value channel='bench/s' dropped=1 [m i=g]]", got[0][17..].bytestr()
}
