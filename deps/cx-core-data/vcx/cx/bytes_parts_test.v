module cx

// bytes_parts_test.v — https://github.com/cx-home/cx-private/issues/2119 M1: a bytes value
// held as its parts (BytesParts, sv_parts, node_flag_parts). Its readers read what they read
// for the same octets held whole (sv_octets): the octets joined (bytes_octets, octets()), the
// one `0x…` image (string_value, scalar_value_str), every emitter's bytes; a writer gets the
// parts unjoined (bytes_parts), and the join is made once, the first time a reader asks.

fn bp_parts() ([]string, string) {
	parts := ['A\xff', '', '\x00\x10', 'xyz'.repeat(1000)]
	return parts, parts.join('')
}

fn test_a_value_held_as_parts_reads_as_its_octets_joined() {
	parts, whole := bp_parts()
	p := new_bytes_parts(parts, whole.len)
	v := sv_parts(p)
	assert v.is_string() && v.is_octets()
	assert !v.is_big() && !v.is_dec()
	q := v.value_parts() or { panic('no parts') }
	assert q.parts.len == 4 && q.total == whole.len
	assert !p.joined(), 'a part list is not joined until a reader asks'
	assert v.string_value() == sv_octets(whole).string_value()
	assert p.joined()
	o := v.octets() or { panic('no octets') }
	assert o == whole
	assert unsafe { o.str[o.len] } == 0
	o2 := v.octets() or { panic('no octets') }
	assert o2.str == o.str, 'joined once: every reader takes the same block'
	assert scalar_value_str_public(v) == scalar_value_str_public(sv_octets(whole))
	assert sv_octets(whole).value_parts() == none
}

fn test_a_bytes_node_keeps_its_parts_until_a_reader_asks() {
	parts, whole := bp_parts()
	p := new_bytes_parts(parts, whole.len)
	n := mk_bytes_parts(p)
	assert n.is_scalar_node() && n.is_string()
	assert n.scalar_kind() == .bytes_type
	assert n.flags & node_flag_parts != 0 && n.flags & node_flag_oct != 0
	got := n.bytes_parts() or { panic('no parts') }
	assert got.parts == parts
	assert !p.joined(), 'bytes_parts hands the parts unjoined'
	// scalar_value and back keeps the parts
	n2 := mk_scalar(.bytes_type, n.scalar_value())
	assert n2.bytes_parts() or { panic('lost parts') }.parts.len == 4
	assert !p.joined()
	whole_n := mk_scalar(.bytes_type, sv_octets(whole))
	assert n.string_value() == whole_n.string_value()
	assert n.bytes_octets() or { '' } == whole
	assert whole_n.bytes_parts() == none
	// under any other ascription the parts are their image, a plain string payload
	s := mk_scalar(.string_type, sv_parts(new_bytes_parts(parts, whole.len)))
	assert s.flags & (node_flag_parts | node_flag_oct) == 0
	assert s.string_value() == whole_n.string_value()
	// a flagged scalar has no columnar form
	assert val_kind(n).kind == .nodes
}

fn test_parts_emit_as_the_octets_held_whole() {
	parts, whole := bp_parts()
	a := mk_bytes_parts(new_bytes_parts(parts, whole.len))
	b := mk_scalar(.bytes_type, sv_octets(whole))
	da := Document{ elements: [mk_element(Element{ name: 'x', items: [a] })] }
	db := Document{ elements: [mk_element(Element{ name: 'x', items: [b] })] }
	assert emit_cx(da) == emit_cx(db)
	assert emit_semantic_json(da) == emit_semantic_json(db)
	assert emit_yaml(da) == emit_yaml(db)
	ba := emit_data_bin(da) or { panic(err) }
	bb := emit_data_bin(db) or { panic(err) }
	assert ba == bb
}
