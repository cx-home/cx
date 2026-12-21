module cx

// ast_bin_wide_count_test.v — cx-core-data#84: ast-bin.md §2, §4.1 and §7.3 ("there is no silent-loss
// path"). A container of 65,536 children or more must travel ast_bin whole — element, sequence, array
// and map, in a single-node frame and in a document — and a count that disagrees with the bytes that
// follow must be refused, never read short. A container of 65,535 children keeps its 16-bit form, byte
// for byte, so every buffer written before the wide tags reads as it did.

fn wide_ints(n int) []Node {
	mut out := []Node{cap: n}
	for i in 0 .. n {
		out << mk_int(i64(i))
	}
	return out
}

fn wide_containers(n int) []Node {
	mut es := []MapEntry{cap: n}
	for i in 0 .. n {
		es << mk_entry('k${i}', mk_int(i64(i)))
	}
	return [
		mk_element(Element{
			name:  'rows'
			items: wide_ints(n)
		}),
		mk_sequence_node(SequenceNode{ items: wide_ints(n) }),
		mk_array_node(ArrayNode{ items: wide_ints(n) }),
		mk_map(es),
	]
}

fn wide_count_of(n Node) int {
	return match n.kind() {
		.element { n.element().items.len }
		.sequence_node { n.sequence_node().items.len }
		.array_node { n.array_node().items.len }
		.map_node { n.map_node().len() }
		else { -1 }
	}
}

fn wide_last_int(n Node) i64 {
	return match n.kind() {
		.element { n.element().items.last().int_value() }
		.sequence_node { n.sequence_node().items.last().int_value() }
		.array_node { n.array_node().items.last().int_value() }
		.map_node { n.map_node().entries().last().value.int_value() }
		else { -1 }
	}
}

fn test_a_node_frame_carries_every_child_at_and_past_65536() {
	for n in [65535, 65536, 65537, 1000000] {
		for c in wide_containers(n) {
			bin := emit_node_bin(c)
			back := node_from_bin(bin) or { panic('n=${n} ${c.kind()}: ${err.msg()}') }
			assert back.kind() == c.kind(), 'n=${n}: ${back.kind()} read back for ${c.kind()}'
			assert wide_count_of(back) == n, 'n=${n} ${c.kind()}: ${wide_count_of(back)} children read back'
			assert wide_last_int(back) == i64(n - 1), 'n=${n} ${c.kind()}: last child ${wide_last_int(back)}'
			assert emit_node_bin(back) == bin, 'n=${n} ${c.kind()}: the read-back node encodes to other bytes'
		}
	}
}

fn test_a_document_carries_every_child_at_and_past_65536() {
	for n in [65535, 65536, 1000000] {
		for c in wide_containers(n) {
			doc := Document{
				elements: [mk_element(Element{
					name:  'doc'
					items: [c]
				})]
			}
			bin := emit_ast_bin(doc)
			back := bin_to_doc(bin) or { panic('n=${n} ${c.kind()}: ${err.msg()}') }
			inner := back.elements[0].element().items[0]
			assert wide_count_of(inner) == n, 'n=${n} ${c.kind()}: ${wide_count_of(inner)} children read back'
			assert wide_last_int(inner) == i64(n - 1)
		}
	}
	// a document of 65,536 top-level elements
	mut tops := []Node{cap: 65536}
	for i in 0 .. 65536 {
		tops << mk_element(Element{
			name: 'e${i}'
		})
	}
	back := bin_to_doc(emit_ast_bin(Document{ elements: tops })) or { panic(err.msg()) }
	assert back.elements.len == 65536
	assert back.elements.last().element().name == 'e65535'
}

fn test_65535_children_keep_the_16_bit_form() {
	// ast-bin.md §4.1: the 0x01 / 0x0F / 0x10 / 0x11 tags with a u16 count up to 65,535
	for c in wide_containers(65535) {
		bin := emit_node_bin(c)
		tag := bin[4]
		assert tag in [u8(0x01), 0x0F, 0x10, 0x11], '${c.kind()}: tag 0x${tag.hex()} for 65,535 children'
	}
	doc := Document{
		elements: [mk_sequence_node(SequenceNode{ items: wide_ints(65535) })]
	}
	assert emit_ast_bin(doc)[4] < 11, 'a document of 65,535 children keeps its envelope version'
}

fn test_a_count_that_disagrees_with_its_bytes_is_refused() {
	// a sequence that says 2 items and carries 3: the frame has bytes past its node
	three := emit_node_bin(mk_sequence_node(SequenceNode{ items: wide_ints(3) }))
	mut said_two := three.clone()
	said_two[5] = 2
	said_two[6] = 0
	if got := node_from_bin(said_two) {
		assert false, 'a count of 2 over 3 items read back as ${wide_count_of(got)} items'
	}
	// a sequence that says 4 items and carries 3: the frame ends inside the count
	mut said_four := three.clone()
	said_four[5] = 4
	if got := node_from_bin(said_four) {
		assert false, 'a count of 4 over 3 items read back as ${wide_count_of(got)} items'
	}
	// the same in a document: a top-level count of 1 over 2 elements
	doc := emit_ast_bin(Document{
		elements: [mk_element(Element{ name: 'a' }), mk_element(Element{ name: 'b' })]
	})
	mut said_one := doc.clone()
	// [u32 size][u8 version][u16 prolog_count=0][u16 elem_count=2]
	assert said_one[7] == 2 && said_one[8] == 0
	said_one[7] = 1
	mut refused := false
	got := bin_to_doc(said_one) or {
		refused = true
		Document{}
	}
	assert refused, 'a document count of 1 over 2 elements read back ${got.elements.len} element(s)'
}

fn test_a_wrapped_count_from_an_old_writer_is_refused() {
	// what the 16-bit writer emitted for 65,536 items: the count 0, then every item's bytes
	full := emit_node_bin(mk_sequence_node(SequenceNode{ items: wide_ints(65536) }))
	mut wrapped := []u8{}
	payload := [u8(0x0F), 0, 0] // tag, u16 count 0
	mut items := []u8{}
	for i in 0 .. 65536 {
		items << emit_node_bin(mk_int(i64(i)))[4..]
	}
	sz := u32(payload.len + items.len)
	wrapped << [u8(sz & 0xFF), u8((sz >> 8) & 0xFF), u8((sz >> 16) & 0xFF), u8(sz >> 24)]
	wrapped << payload
	wrapped << items
	assert wrapped != full
	if got := node_from_bin(wrapped) {
		assert false, 'a wrapped count read back as ${wide_count_of(got)} items without an error'
	}
}
