module fabric

import cx
import code { bus_null, render_canonical, xsp_decode_at, xsp_frame_octets }

// cx-platform-fabric#11 (the scan is what an emit costs its reader once the
// turn is short: ~360 ns a small emit and ~1.2 us a 1 KB one against ~100 ns
// of turn, one thread, box-p): the emit scan walked a quoted value twice more
// after reading it (is it an ident, then the renderer's quote chooser through
// a string builder), built a list of five names to ask whether an element's
// name is one of them, and answered a record that carried a whole parsed
// document's header by value through every copy of it. The scan reads a value
// once (plain and ident-part in one pass, fs_scan_tbl), writes a plain
// value's quoted image itself — no quote and no backslash in it, so nothing
// to escape — and FsPre holds the general path's document by reference.
// What it answers is the general path's, octet for octet.

fn sl_raw(text string) []u8 {
	return xsp_frame_octets(1, 9, '', false, false, text.bytes()) or { panic(err) }
}

fn sl_same(v string) {
	text := '[emit channel="bench/s" [value [m i="${v}" second-one="${v}"]]]'
	raw := sl_raw(text)
	p := fs_pre_scan_emit(raw, render_canonical(bus_null()))
	assert p.scanned, 'not scanned: ${v}'
	node := xsp_decode_at(raw, 0)
	g := fs_pre_parse(*node.element())
	assert g.done && g.ok
	assert p.ev_frame.bytestr() == g.ev_frame.bytestr(), v
	assert p.reply == g.reply
	gv := fs_emit_value(g.doc.elements[0].element()) or { panic('no value') }
	pb := cx.codec_emit_bytes_node('ast', fs_pre_value(p) or { panic('no value') }) or { panic(err) }
	gb := cx.codec_emit_bytes_node('ast', gv) or { panic(err) }
	assert pb == gb, v
}

fn test_a_values_image_is_the_renderers() {
	for v in ['', 'x', 'true', 'false', 'null', 'nan', 'inf', '-inf', '12345', '-1', '1.5', '1e9', '.5', '_', '_x',
		'_1', 'a-b_c9', 'A', 'Zz-', '-a', 'a b', 'a.b', 'a/b', 'a,b', 'a=b', 'a;b', 'a!b', 'a#b', 'a%b', 'a(b)',
		'a*b', 'a+b', 'a?b', 'a^b', 'a`b', 'a|b', 'a~b', ' ', ' a', 'a ', '0x10', '2026-11-28', 'T', 'yes', 'no',
		'x'.repeat(16), 'x'.repeat(17), 'x'.repeat(1024), 'x'.repeat(500) + ' ' + 'x'.repeat(500),
		'x'.repeat(1023) + '.', '1' + 'x'.repeat(1023), '_' + 'x'.repeat(1023), 'true' + 'x'.repeat(30),
		'e'.repeat(17), 'inf' + 'f'.repeat(20)] {
		sl_same(v)
	}
}

fn test_the_scan_refuses_what_it_refused() {
	for v in ['a"b', "a'b", 'a\\b', 'a\$b', 'a{b', 'a}b', 'a[b', 'a]b', 'a<b', 'a>b', 'a&b', 'a:b', 'a@b', 'a\tb',
		'a\nb', 'é', 'a\x7fb'] {
		raw := sl_raw('[emit channel="bench/s" [value [m i="${v}"]]]')
		p := fs_pre_scan_emit(raw, render_canonical(bus_null()))
		assert !p.scanned, 'scanned: ${v}'
	}
	for name in ['true', 'false', 'null', 'ref', 'err'] {
		p := fs_pre_scan_emit(sl_raw('[emit channel="bench/s" [value [${name} i="1"]]]'), render_canonical(bus_null()))
		assert !p.scanned, 'scanned [${name}]'
	}
	for name in ['tru', 'truer', 'nul', 'refs', 'er', 'errs', 'm'] {
		p := fs_pre_scan_emit(sl_raw('[emit channel="bench/s" [value [${name} i="1"]]]'), render_canonical(bus_null()))
		assert p.scanned, 'not scanned [${name}]'
	}
}

fn test_the_scans_record_is_small() {
	// the general path's parsed document rides by reference: a scanned emit's record is copied into its
	// reader's batch and out again for its turn
	assert sizeof(FsPre) <= 160, 'FsPre is ${sizeof(FsPre)} octets'
	assert fs_scan_tbl.len == 256
}
