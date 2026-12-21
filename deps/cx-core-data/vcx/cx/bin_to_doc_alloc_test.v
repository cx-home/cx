module cx

// bin_to_doc_alloc_test.v — https://github.com/cx-home/cx-platform-store/issues/61: every wire read of
// the store client decodes the daemon's reply image (cx-platform-store gad_wire_reply -> bin_to_doc),
// and the client's collections are the read row's p99. An element decoded without metadata (no
// anchor, merge, type, id or body reference: every element of a stored document) must cost its
// bytes, not a metadata record: ElementMeta is a heap struct, so building one by value to learn it
// is empty was a heap copy (two, with element_meta_is_empty's by-value parameter) — about 1.15 KB
// an element. What a decode allocates is read as the bytes the decoding thread allocated
// (gc_thread_allocated: monotone; 0 under a collector that does not count, and the bounds then hold
// trivially). The tree it answers is pinned beside it: the cut changes what is allocated, never
// what is decoded.

// the read row's document (cx-platform-reference store-compare/arm-cx.cx, one per read)
const btd_read_doc = "[doc id=w1-4711 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=w1-4711 p=cites o=d0000001]]"

// btd_bytes answers the bytes one call of `f` allocates on this thread, after one warm call
fn btd_bytes(f fn ()) u64 {
	f()
	b0 := gc_thread_allocated()
	f()
	return gc_thread_allocated() - b0
}

fn btd_image(text string) []u8 {
	return emit_ast_bin(parse(text) or { panic(err) })
}

fn test_the_decoded_tree_is_the_tree_it_was() {
	img := btd_image(btd_read_doc)
	d := bin_to_doc(img) or { panic(err) }
	assert emit_ast_bin(d) == img
	assert d.elements.len == 1
	root := d.elements[0].element()
	assert root.name == 'doc'
	assert isnil(root.meta)
	assert root.attrs.len == 3
	assert root.items.len == 4
	for it in root.items {
		assert isnil(it.element().meta)
	}
	// an element that carries metadata still reads it back
	m := bin_to_doc(btd_image("[doc &a1 id=1 [n 7]]")) or { panic(err) }
	me := m.elements[0].element()
	assert !isnil(me.meta)
	assert me.anchor() or { '' } == 'a1'
	assert emit_ast_bin(m) == btd_image("[doc &a1 id=1 [n 7]]")
}

// 8,828 bytes on data main 0ab46d6 for the 364-byte image (24x; cx.parse of the text is 6,235):
// 5 elements x ~1,150 bytes of ElementMeta copies; 3,152 without them (8.57x: a string for every
// name, value and type tag, the attribute and item buffers, the element blocks). The bound: nine
// times the image (3,312 bytes for this one).
fn test_decoding_the_read_rows_document_allocates_at_most_nine_times_its_image() {
	img := btd_image(btd_read_doc)
	spent := btd_bytes(fn [img] () {
		_ := bin_to_doc(img) or { panic(err) }
	})
	assert spent <= 9 * u64(img.len), 'decoding a ${img.len}-byte image allocated ${spent} bytes (${f64(spent) / f64(img.len):.2f}x)'
}

// k more elements without metadata cost the decode no fixed record each: [a [b]...] with 64 more
// empty children allocates at most 256 bytes a child more (a Node in the items buffer, the
// Element block, the name: 236 at the cut) — not the 1,372 it was
fn test_an_element_without_metadata_costs_no_metadata_record() {
	one := btd_image('[a [b]]')
	mut s := '[a'
	for _ in 0 .. 65 {
		s += ' [b]'
	}
	many := btd_image(s + ']')
	s1 := btd_bytes(fn [one] () {
		_ := bin_to_doc(one) or { panic(err) }
	})
	s65 := btd_bytes(fn [many] () {
		_ := bin_to_doc(many) or { panic(err) }
	})
	per := (s65 - s1) / 64
	assert per <= 256, '${per} bytes a decoded element without metadata'
}
