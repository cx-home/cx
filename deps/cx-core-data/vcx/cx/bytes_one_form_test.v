module cx

// bytes_one_form_test.v — cx-core-data#56: a bytes value has ONE in-memory
// form, the `0x…` hex image the text readers hold and every emitter reads.
// data_bin's decoder held the raw octets (a decoded XSP payload re-emitted
// them verbatim: cx:canonical CXER4100 invalid UTF-8), and its encoder erased
// the kind to the string tag 0x30. Both directions now meet the image.

fn test_bytes_data_bin_round_trip_keeps_the_kind_and_the_image() {
	doc := parse('[x::bytes 0x41ff]') or { panic(err) }
	want := emit_cx(doc)
	assert want.contains('0x41ff'), want
	bin := emit_data_bin(doc) or { panic(err) }
	// the bytes tag 0x33, length 2, the two octets — never the string tag
	mut found := false
	for i := 0; i + 3 < bin.len; i++ {
		if bin[i] == 0x33 && bin[i + 1] == 0x02 && bin[i + 2] == 0x41 && bin[i + 3] == 0xff {
			found = true
			break
		}
	}
	assert found, 'the bytes scalar did not ride tag 0x33 with its octets: ${bin.hex()}'
	back := parse_data_bin(bin) or { panic(err) }
	assert emit_cx(back) == want
}

fn test_bytes_decoded_from_data_bin_hold_the_image() {
	for src in ['[x::bytes 0x00ff10]', '[x {a: 0x00ff10::bytes}]'] {
		doc := parse(src) or { panic(err) }
		back := parse_data_bin(emit_data_bin(doc) or { panic(err) }) or { panic(err) }
		got := emit_cx(back)
		// the raw octets 00 ff 10 written verbatim are not UTF-8 — the image is
		assert got.contains('0x00ff10'), '${src}: decoded to ${got.bytes().hex()}'
		assert emit_cx(back) == emit_cx(doc), src
	}
}

// cx-core-data#63: bytes_view is a NON-OWNING view over a string's bytes, so
// it must not claim a managed buffer — a `[]u8{}` literal carries `.managed`,
// and slicing a view that kept it ran array_slice -> mark_buffer_has_slices,
// which writes has_slices into the ArrayDataHeader it assumes sits just
// before the data: the bytes before the STRING's buffer (a malloc chunk
// header or a neighbouring object; ASan: heap-buffer-overflow WRITE 4 bytes
// before the region, reached by [?lib 'cx-platform/flow']).
fn test_bytes_view_does_not_claim_a_managed_buffer() {
	src := 'abc'.repeat(30) // built at runtime: a heap buffer, not a literal
	v := unsafe { bytes_view(src) }
	assert !v.flags.has(.managed)
	assert v.len == src.len
	guard_at := unsafe { &u8(voidptr(usize(src.str) - 16)) }
	mut guard := []u8{len: 16}
	for i in 0 .. 16 {
		guard[i] = unsafe { guard_at[i] }
	}
	s := v[3..9]
	assert s.bytestr() == 'abcabc'
	assert !s.flags.has(.managed)
	for i in 0 .. 16 {
		assert unsafe { guard_at[i] } == guard[i], 'a slice of a bytes_view wrote byte ${i - 16} before the string buffer'
	}
	assert src == 'abc'.repeat(30)
}
