module cxstore

// cx-platform-store#60: a flush frames each record onto its one append buffer
// (pack_active_put_record, pack_active_put_refs_record) — the bytes are the
// record forms pack_active_record and pack_active_refs_record answer, which the
// replay reads (active_log_index_test.v, store_active_log_test.v and
// store_binary_digests_test.v read them back).

fn test_a_refs_record_framed_in_place_has_the_record_bytes() {
	for text in [true, false] {
		refs := 'R doc/a sha256:00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff\n'
		body := if text { refs.bytes() } else { digest_pack_form(refs.bytes()) }
		mut want := []u8{}
		pack_active_put_u32(mut want, 0)
		pack_active_put_u32(mut want, u32(body.len))
		want << body
		pack_active_put_u32(mut want, crc32_ieee(want))
		mut got := [u8(0xAA)]
		pack_active_put_refs_record(mut got, refs, text)
		assert got[1..] == want, 'text=${text}'
		assert pack_active_refs_record(refs, text) == want
	}
	p := KeyedPayload{
		key:  []u8{len: 32, init: u8(3)}
		blob: []u8{len: 50, init: u8(5)}
	}
	mut want := []u8{}
	pack_active_put_u32(mut want, 32)
	pack_active_put_u32(mut want, 50)
	want << p.key
	want << p.blob
	pack_active_put_u32(mut want, crc32_ieee(want))
	mut got := [u8(0xAA), 0xBB]
	pack_active_put_record(mut got, p)
	assert got[2..] == want
	assert pack_active_record(p) == want
}
