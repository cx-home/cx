module cx

// bytes_octets_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64): a chunk read as bytes wrote its
// `0x…` image — two digits an octet — and [$bytes:to-string-utf8] decoded the image again:
// io_read_image, bytes_image_octets and the reads under them were ~80 ms of the run's ~300 ms of
// user time, and every 1 MiB chunk made a 2 MiB image nothing read as text. A bytes value may be
// held as its octets (sv_octets, node_flag_oct — the shape of sv_big and sv_dec): every reader of
// the string still gets the one image (cx-core-data#56), rendered when it asks.

fn bo_octets(n int) string {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8((i * 7 + i / 256 + 1) & 0xff)
	}
	return b.bytestr()
}

fn bo_image(o string) string {
	lower := '0123456789abcdef'
	mut out := []u8{cap: 2 + 2 * o.len}
	out << `0`
	out << `x`
	for c in o.bytes() {
		out << lower[c >> 4]
		out << lower[c & 15]
	}
	return out.bytestr()
}

// the value: a string-kind value that knows its octets and renders the one image
fn test_a_value_held_as_octets_renders_the_image() {
	for n in [0, 1, 2, 7, 8, 9, 31, 32, 33, 255, 256, 257, 4099] {
		o := bo_octets(n)
		v := sv_octets(o)
		assert v.kind() == .string_kind
		assert v.is_string()
		assert v.is_octets()
		assert !v.is_big() && !v.is_dec()
		got := v.octets() or { panic('no octets of ${n}') }
		assert got == o
		assert v.string_value() == bo_image(o), 'image of ${n} octets'
		assert scalar_value_str_public(v) == bo_image(o)
	}
	assert sv_octets('').string_value() == '0x'
	assert sv_octets('A\xff\x00\x10').string_value() == '0x41ff0010'
	plain := sv_string('0x41ff')
	assert !plain.is_octets()
	assert plain.octets() == none
}

// the node: a bytes scalar under node_flag_oct; its readers get the image, bytes_octets the octets
fn test_a_bytes_node_keeps_its_octets() {
	o := 'A\xff\x00\x10'
	n := mk_scalar(.bytes_type, sv_octets(o))
	assert n.is_scalar_node()
	assert n.is_string()
	assert n.scalar_kind() == .bytes_type
	assert n.string_value() == '0x41ff0010'
	held := n.bytes_octets() or { panic('the node lost its octets') }
	assert held == o
	sv := n.scalar_value()
	assert sv.is_octets()
	assert sv.string_value() == '0x41ff0010'
	// a node built again from its value keeps the octets
	n2 := mk_scalar(.bytes_type, sv)
	assert (n2.bytes_octets() or { '' }) == o
	// an image-held bytes node has no octets to hand out
	img := mk_scalar(.bytes_type, sv_string('0x41ff0010'))
	assert img.bytes_octets() == none
	assert mk_scalar(.int_type, sv_int(7)).bytes_octets() == none
	// octets under any other ascription are the image, a plain string payload
	s := mk_scalar(.string_type, sv_octets(o))
	assert s.bytes_octets() == none
	assert s.string_value() == '0x41ff0010'
	d := mk_scalar(.invalid_type, sv_octets(o))
	assert d.string_value() == '0x41ff0010'
}

// every emitter and the binary form read the same bytes as from the image-held value
fn test_octets_emit_as_the_image_does() {
	o := bo_octets(300)
	a := mk_scalar(.bytes_type, sv_octets(o))
	b := mk_scalar(.bytes_type, sv_string(bo_image(o)))
	da := Document{ elements: [mk_element(Element{ name: 'x', items: [a] })] }
	db := Document{ elements: [mk_element(Element{ name: 'x', items: [b] })] }
	assert emit_cx(da) == emit_cx(db)
	assert emit_cx(da).contains(bo_image(o))
	assert emit_semantic_json(da) == emit_semantic_json(db)
	assert emit_ast_json(da) == emit_ast_json(db)
	assert emit_yaml(da) == emit_yaml(db)
	ba := emit_data_bin(da) or { panic(err) }
	bb := emit_data_bin(db) or { panic(err) }
	assert ba == bb
	back := parse_data_bin(ba) or { panic(err) }
	assert emit_cx(back).contains(bo_image(o))
	// as a map value and as a map key
	ma := mk_map([MapEntry{ key_type: .bytes_type, key_value: a.scalar_value(), value: a }])
	mb := mk_map([MapEntry{ key_type: .bytes_type, key_value: b.scalar_value(), value: b }])
	ea := Document{ elements: [mk_element(Element{ name: 'm', items: [ma] })] }
	eb := Document{ elements: [mk_element(Element{ name: 'm', items: [mb] })] }
	assert emit_cx(ea) == emit_cx(eb)
	assert ma.map_entries()[0].key_str() == bo_image(o)
	assert ma.map_entries()[0].key_image_is(bo_image(o))
}
