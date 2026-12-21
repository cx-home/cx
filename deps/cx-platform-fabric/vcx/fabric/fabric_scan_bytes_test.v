module fabric

import code { bus_null, bus_str, is_err_value, render_canonical, xsp_decode_at, xsp_frame_octets }
import store
import sync

// cx-platform-fabric#11 (a sample of the scan and the turn in a loop, one
// thread, box-p state/f11k: of ~350 ns a small emit, a quarter was the scan
// writing its event frame an octet a call — every `[`, space, `=` and quote
// an array push, every header octet an array set — 7 % the fabric handle's
// number read from its text for every emit, and four string copies an emit
// of which three are the same names every time): the scan writes its frame
// through a cursor into one buffer, keeps the names it has seen (a channel,
// an element's name, an attribute's name: FsNames, its reader's), and the
// turn keeps the open fabric it stores the latest value in (FsConn.em_fab).

fn sb_raw(stream int, text string) []u8 {
	return xsp_frame_octets(1, u64(stream), '', false, false, text.bytes()) or { panic(err) }
}

fn test_the_scan_keeps_the_names_it_has_seen() {
	nt := render_canonical(bus_null())
	mut names := FsNames{}
	a := fs_pre_scan_emit_in(sb_raw(1, '[emit channel="bench/s" [value [m i="1" p="x"]]]'), nt, mut names)
	b := fs_pre_scan_emit_in(sb_raw(2, '[emit channel="bench/s" [value [m i="2" p="y"]]]'), nt, mut names)
	assert a.scanned && b.scanned
	// one string for the channel, the element's name and each attribute's name; a value is its own
	assert a.ev_label.str == b.ev_label.str
	// (the value is its text in the event frame: its head name is the one string the scan keeps of it)
	assert a.val_head.str == b.val_head.str
	av := fs_pre_value(a) or { panic('no value') }
	bv := fs_pre_value(b) or { panic('no value') }
	assert render_canonical(av) == "[m i='1' p=x]" && render_canonical(bv) == "[m i='2' p=y]"
	// what it answers is what the scan without kept names answers, and the general path
	for k, text in ['[emit channel="bench/s" [value [m i="3"]]]', '[emit channel="other" [value [m i="3" [n a="b" [o]]]]]',
		'[emit channel="bench/s" [value [a1 b1="1" c1="2" d1="3" e1="4" f1="5" g1="6" h1="7" i1="8" j1="9" k1="10"]]]',
		'[emit channel="bench/s" [value [a1 b1="1" c1="2" d1="3" e1="4" f1="5" g1="6" h1="7" i1="8" j1="9" k1="10"]]]',
		'[emit channel="bench/s" [value [m i="${'x'.repeat(1024)}"]]]'] {
		raw := sb_raw(10 + k, text)
		p := fs_pre_scan_emit_in(raw, nt, mut names)
		q := fs_pre_scan_emit(raw, nt)
		node := xsp_decode_at(raw, 0)
		g := fs_pre_parse(*node.element())
		assert p.scanned && q.scanned && g.done && g.ok, text
		assert p.ev_frame == q.ev_frame && p.ev_frame == g.ev_frame, text
		assert p.reply == q.reply && p.reply == g.reply, text
		assert p.ev_label == g.ev_label && p.stream == 10 + k
		gv := fs_emit_value(g.doc.elements[0].element()) or { panic('no value') }
		assert render_canonical(fs_pre_value(p) or { panic('no value') }) == render_canonical(gv), text
		assert p.ev_frame.cap <= raw.len + 64
	}
}

fn test_the_turn_keeps_its_open_fabric() {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.cfg.grants['did:key:pub'] = [FabricGrant{
		action: 'publish'
		scope:  '*'
	}]
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://sb-fab'), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	srv.mounts['t'] = &FsMount{
		name:         'main'
		tenant:       't'
		journal_elem: jn
		fab_elem:     fb
		store_url:    'mem://sb-fab'
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		principal:   'did:key:pub'
		tenant:      't'
	}
	mut p := srv.conns[1] or { panic('no connection') }
	nt := render_canonical(bus_null())
	for i in 0 .. 3 {
		fs_emit_scanned_locked(mut srv, mut p, fs_pre_scan_emit(sb_raw(20 + i, '[emit channel="bench/s" [value [m i="${i}"]]]'),
			nt))
	}
	assert !isnil(p.em_fab), 'the turn looked its fabric up for every emit'
	assert render_canonical(fabric_read([fb, bus_str('t/bench/s')])) == "[m i='2']"
	for _ in 0 .. 3 {
		f := p.out_pop() or { panic('no reply') }
		assert f[1] == 3
	}
	// a fabric that is closed is refused as the embedded emit refuses it
	want := fabric_emit([fb, bus_str('t/bench/s'), bus_null()])
	assert !is_err_value(want)
	assert !is_err_value(fabric_close([fb]))
	refused := fabric_emit([fb, bus_str('t/bench/s'), bus_null()])
	assert is_err_value(refused)
	fs_emit_scanned_locked(mut srv, mut p, fs_pre_scan_emit(sb_raw(30, '[emit channel="bench/s" [value [m i="9"]]]'),
		nt))
	f := p.out_pop() or { panic('no answer') }
	assert f[1] == 7, 'an emit into a closed fabric was answered ${f[1]}'
	g := fs_text_frame_bytes('error', 30, refused) or { panic('encode') }
	assert f == g
}
