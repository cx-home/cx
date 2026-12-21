module fabric

import cx
import code { bus_null, render_canonical, xsp_decode_at, xsp_frame_octets }
import sync

// cx-platform-fabric#11 (one publisher 43k events/s of 1 KB against NATS
// core's 139k, box-p r9x): an emit's request was walked three times on its
// reader — the frame decoded to a [frame …] element, the payload text parsed,
// the value rendered back to canonical text for the event frame. The reader
// scans an emit of one plain shape from the frame's octets
// (fs_pre_scan_emit): the channel, the value, the event frame and the null
// reply in one pass, and the emit turn runs from them
// (fs_emit_scanned_locked). Anything else is the general path's. The scan is
// held to the general path here: for every request it takes, the same value,
// the same event frame, the same reply.

fn es_raw(text string) []u8 {
	return xsp_frame_octets(1, 9, '', false, false, text.bytes()) or { panic(err) }
}

// es_general — the general path's FsPre of the request frame `raw`
fn es_general(raw []u8) FsPre {
	node := xsp_decode_at(raw, 0)
	assert node.is_element()
	return fs_pre_parse(*node.element())
}

fn es_scan(text string) FsPre {
	return fs_pre_scan_emit(es_raw(text), render_canonical(bus_null()))
}

// es_same — the scan took `text` and answers what the general path answers
fn es_same(text string) {
	raw := es_raw(text)
	p := fs_pre_scan_emit(raw, render_canonical(bus_null()))
	assert p.scanned, 'not scanned: ${text}'
	g := es_general(raw)
	assert g.done && g.ok, 'the general path refuses: ${text}'
	assert p.stream == 9
	assert p.ev_label == g.ev_label, text
	assert p.ev_frame.bytestr() == g.ev_frame.bytestr(), text
	assert p.reply == g.reply, text
	gv := fs_emit_value(g.doc.elements[0].element()) or { panic('no value: ${text}') }
	assert render_canonical(fs_pre_value(p) or { panic('no value') }) == render_canonical(gv), text
	pb := cx.codec_emit_bytes_node('ast', fs_pre_value(p) or { panic('no value') }) or { panic(err) }
	gb := cx.codec_emit_bytes_node('ast', gv) or { panic(err) }
	assert pb == gb, 'the value is not the one the reader builds: ${text}'
}

fn test_the_scan_answers_what_the_general_path_answers() {
	long := 'x'.repeat(1024)
	for text in [
		'[emit channel="bench/s" [value [m i="5"]]]',
		'[emit channel="bench/s" [value [m i="5" p="${long}"]]]',
		"[emit channel='coord/f' [value [m i='3']]]",
		'[emit channel="coord" [value [m]]]',
		'[emit channel="a b" [value [m note="two words" n="" k="x-1_y"]]]',
		'[emit channel="c" [value [m a="true" b="false" c="null" d="inf" e="nan" f="e5"]]]',
		'[emit channel="c" [value [m a="1" b="-1" c="1.5" d="0x1f" e="1_000" f="_1" g="_"]]]',
		'[emit channel="c" [value [m a="2026-01-01" b="07-32-00" c="1h30m" d="P1D" e="3mo"]]]',
		'[emit channel="c" [value [m a="pkg.mod" b="a/b" c="a,b" d="a=b" e="a;b" f="a#b" g="(a" h="a)"]]]',
		'[emit channel="c" [value [m a="x" [n b="y" [o c="z"]] [n b="w"]]]]',
		'[emit channel="c" [value [order-line sku="ab-12" qty="3" [note text="handle with care"]]]]',
		'[emit channel="true" [value [m a="Infinity" b="NaN" c="TRUE" d="Null" e="e" f="E1" g="x1h"]]]',
		'[emit channel="c" [value [m a="_1_000" b="__" c="a-" d="-" e="+" f="." g="1e5" h="1e" i="-a"]]]',
	] {
		es_same(text)
	}
}

fn test_the_scan_leaves_every_other_request_to_the_general_path() {
	for text in [
		'[read channel="coord/f"]',
		'[emit channel="coord/f"]',
		'[emit channel="" [value [m]]]',
		'[emit channel=coord [value [m]]]',
		'[emit channel="c" [value [m i=5]]]',
		'[emit channel="c" [value [m i="a\\nb"]]]',
		'[emit channel="c" [value [m i="it\'s"]]]',
		'[emit channel="c" [value [m i="a:b"]]]',
		'[emit channel="c" [value [m i="07:32:00"]]]',
		'[emit channel="c" [value [m i="@a"]]]',
		'[emit channel="c" [value [m i="é"]]]',
		'[emit channel="c" [value [m text]]]',
		'[emit channel="c" [value [m "text"]]]',
		'[emit channel="c" [value "text"]]',
		'[emit channel="c" [value 5]]',
		'[emit channel="c" [value [m i="1" i="2"]]]',
		'[emit channel="c" [value [m [n] i="1"]]]',
		'[emit channel="c" [value [M i="1"]]]',
		'[emit channel="c" [value [m I="1"]]]',
		'[emit channel="c" [value [m.n i="1"]]]',
		'[emit channel="c" [value [true]]]',
		'[emit channel="c" [value [ref a="b"]]]',
		'[emit channel="c" [value [err a="b"]]]',
		'[emit channel="c"  [value [m]]]',
		'[emit channel="c" [value [m ]]]',
		'[emit channel="c" [value [m] ]]',
		'[emit channel="c" [value [m]] ]',
		'[emit channel="c" [value [m]]] ',
		' [emit channel="c" [value [m]]]',
		'[emit channel="c" [value [m]] [value [n]]]',
		'[emit channel="c" x="1" [value [m]]]',
		'[emit channel="c" [value [m][n]]]',
		'[emit channel="c" [value [m] [n]]]',
		'[emit channel="c" [value [a [b [c [d [e [f [g [h [i]]]]]]]]]]]',
	] {
		p := es_scan(text)
		assert !p.scanned, 'scanned: ${text}'
		assert p.ev_frame.len == 0 && p.reply.len == 0
	}
	// a frame that is no plain text request: a frame principal, a flag, a
	// payload length that is not the frame's, another type
	text := '[emit channel="c" [value [m i="1"]]]'
	nt := render_canonical(bus_null())
	with_principal := xsp_frame_octets(1, 9, 'did:key:z6Mk', false, false, text.bytes()) or {
		panic(err)
	}
	assert !fs_pre_scan_emit(with_principal, nt).scanned
	eos := xsp_frame_octets(1, 9, '', true, false, text.bytes()) or { panic(err) }
	assert !fs_pre_scan_emit(eos, nt).scanned
	binary := xsp_frame_octets(1, 9, '', false, true, text.bytes()) or { panic(err) }
	assert !fs_pre_scan_emit(binary, nt).scanned
	event := xsp_frame_octets(2, 9, '', false, false, text.bytes()) or { panic(err) }
	assert !fs_pre_scan_emit(event, nt).scanned
	mut short := es_raw(text)
	short << ` `
	assert !fs_pre_scan_emit(short, nt).scanned
}

// the scan writes a long letter-led ident-shaped value bare without asking
// cx.cx_would_autotype (fs_scan_ident_ask): none of these auto-types
fn test_a_long_letter_led_ident_run_does_not_auto_type() {
	for head in ['x', 'e', 'E', 'inf', 'nan', 'true', 'null', 'P', 'T', 'Z', 'a1', 'e1', 'x-1',
		'h1', 'ms', 'a_1', 'd1h', 'e-1', 'E-1', 'f_', 'b0', 'o7', 'xff'] {
		for fill in ['x', '1', '_1', '-1', 'e1', '0', 'f', 'h1', 'm'] {
			mut s := head
			for s.len <= fs_scan_ident_ask {
				s += fill
			}
			assert !cx.cx_would_autotype(s), 'auto-types: ${s}'
			assert !cx.cx_would_autotype(s + fill.repeat(40)), 'auto-types: ${s}…'
		}
	}
}

fn es_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.conns[1] = &FsConn{
		id:          1
		open:        true
		established: true
		principal:   'did:key:pub'
		tenant:      't'
	}
	return srv
}

fn es_out(mut srv FabricServer) []string {
	mut c := srv.conns[1] or { panic('no connection') }
	mut out := []string{}
	for {
		b := c.out_pop() or { break }
		out << b.bytestr()
	}
	return out
}

// the scanned emit's turn refuses what the general emit's turn refuses, with
// the same frame: no publish grant, then (granted) no fabric mounted
fn test_the_scanned_emits_turn_refuses_as_the_general_turn() {
	raw := es_raw('[emit channel="coord/f" [value [m i="3"]]]')
	p := fs_pre_scan_emit(raw, render_canonical(bus_null()))
	assert p.scanned
	fe := *xsp_decode_at(raw, 0).element()
	for granted in [false, true] {
		mut srv := es_server()
		if granted {
			srv.cfg.grants['did:key:pub'] = [
				FabricGrant{
					action: 'publish'
					scope:  '*'
				},
			]
		}
		mut c := srv.conns[1] or { panic('no connection') }
		fs_dispatch_locked(mut srv, mut c, fe)
		want := es_out(mut srv)
		assert want.len == 1
		assert want[0].contains(if granted { 'E_FABRIC_TENANT' } else { 'E_FABRIC_DENIED' }), want[0]
		fs_emit_scanned_locked(mut srv, mut c, p)
		got := es_out(mut srv)
		assert got == want
		assert !srv.pre.scanned, 'the turn left its request on the server'
	}
}
