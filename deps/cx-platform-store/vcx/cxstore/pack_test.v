module cxstore

import os

fn tmp_pack(name string) string {
	return os.join_path(os.temp_dir(), name)
}

fn test_pack_roundtrip_and_dedup() {
	path := tmp_pack('cxstore_pack_rt.cxpack')
	os.rm(path) or {}
	payloads := [
		'hello'.bytes(),
		'world'.bytes(),
		'cx content-addressed object'.bytes(),
		'hello'.bytes(), // duplicate → logical dedup
	]
	write_pack(path, payloads) or {
		assert false, 'write_pack failed: ${err}'
		return
	}
	r := open_pack(path) or {
		assert false, 'open_pack failed: ${err}'
		return
	}
	// duplicate collapsed → 3 unique objects
	assert r.count == 3

	uniques := [
		'hello'.bytes(),
		'world'.bytes(),
		'cx content-addressed object'.bytes(),
	]
	for p in uniques {
		h := object_name(p)
		got := r.get(h) or {
			assert false, 'missing object ${p.bytestr()}'
			return
		}
		assert got == p
		assert r.has(h)
	}

	// unknown hash → none
	unknown := object_name('not stored'.bytes())
	if _ := r.get(unknown) {
		assert false, 'unexpected hit for absent hash'
	}
	assert !r.has(unknown)

	os.rm(path) or {}
}

fn test_object_name_is_stable_and_distinct() {
	a1 := object_name('payload-A'.bytes())
	a2 := object_name('payload-A'.bytes())
	b := object_name('payload-B'.bytes())
	assert a1.len == 32
	assert a1.hex() == a2.hex() // deterministic
	assert a1.hex() != b.hex() // collision-free for distinct content
}

fn test_corrupt_header_rejected() {
	path := tmp_pack('cxstore_pack_corrupt.cxpack')
	os.rm(path) or {}
	write_pack(path, ['x'.bytes()]) or {
		assert false, 'write_pack failed: ${err}'
		return
	}
	mut data := os.read_bytes(path) or {
		assert false, 'read failed'
		return
	}
	// flip a byte inside the header (version field) → header crc must fail
	data[8] = data[8] ^ 0xFF
	os.write_file_array(path, data) or {
		assert false, 'rewrite failed'
		return
	}
	if _ := open_pack(path) {
		assert false, 'corrupt header was not rejected'
	}
	os.rm(path) or {}
}

fn test_truncated_file_rejected() {
	path := tmp_pack('cxstore_pack_trunc.cxpack')
	os.rm(path) or {}
	write_pack(path, ['alpha'.bytes(), 'beta'.bytes()]) or {
		assert false, 'write_pack failed: ${err}'
		return
	}
	mut data := os.read_bytes(path) or {
		assert false, 'read failed'
		return
	}
	// drop the trailing footer-length suffix → must be rejected cleanly
	truncated := data[..data.len - 12].clone()
	os.write_file_array(path, truncated) or {
		assert false, 'rewrite failed'
		return
	}
	if _ := open_pack(path) {
		assert false, 'truncated pack was not rejected'
	}
	os.rm(path) or {}
}

// cx-platform-store#15: a pack this engine writes is STAMPED and carries
// FOOTER BLOCKS (header flags bits 1 and 2) — its open reads the header, the
// footer trailer and the block table, never the whole index; a corrupt index
// block is caught at the first lookup that reaches it (a typed miss), not by
// a CRC pass over the footer at every open.
fn test_pack_footer_blocks_are_checked_on_first_touch() {
	path := os.join_path(os.temp_dir(), 'cxpack_fblk_${os.getpid()}.cxpack')
	defer {
		os.rm(path) or {}
	}
	mut payloads := [][]u8{}
	for i in 0 .. 4000 {
		payloads << 'object ${i} ${'y'.repeat(20)}'.bytes()
	}
	write_pack(path, payloads) or { panic(err) }
	mut data := os.read_bytes(path) or { panic(err) }
	assert read_u16(data, 10) & pack_flag_stamped != 0
	assert read_u16(data, 10) & pack_flag_footer_blocks != 0
	r0 := parse_pack(data) or { panic(err) }
	assert r0.fbody_len > 2 * pack_footer_block, 'the index spans several blocks (${r0.fbody_len})'
	// every payload reads back through the lazily checked index
	for p in payloads {
		got := r0.get(object_name(p)) or { panic('missing') }
		assert got == p
	}
	// corrupt one byte in footer block 1 (an index record's hash)
	at := r0.fbody + pack_footer_block + 7
	data[at] = data[at] ^ 0x01
	r1 := parse_pack(data) or { panic('the open must not read block 1: ${err.msg()}') }
	mut misses := 0
	for p in payloads {
		if _ := r1.get(object_name(p)) {
		} else {
			misses++
		}
	}
	assert misses > 0, 'a lookup that reaches the corrupt block is a miss'
	assert !r1.fchk(r1.fbody + pack_footer_block, 1)
	// the header block still refuses at open
	data[at] = data[at] ^ 0x01
	data[r0.fbody + 1] = data[r0.fbody + 1] ^ 0x01
	parse_pack(data) or {
		assert err.msg().contains('crc'), err.msg()
		return
	}
	assert false, 'a corrupt footer block 0 must refuse the open'
}
