module cxstore

import os

// The packed byte form (store.md §10.1, "Digests are stored as 32 bytes";
// cx-private#784): unpack(pack(b)) == b for every b, each address and each
// 64-digit hex run stored as 32 bytes, and malformed escapes refused.

const dpk_addr_a = 'sha2-256:852210aae5dc1c4c973a9fcbb1e7b17467a39c97fd9b56dc2b46399a24016f92'
const dpk_hex_b = '47d267648601442688db27b215a09c2156a39dfc713a5af3ed646319bd55739b'

fn dpk_round(b []u8) []u8 {
	p := digest_pack(b) or { return b }
	assert p.len < b.len, 'a packed form is always shorter'
	u := digest_unpack(p) or { panic('unpack: ${err.msg()}') }
	assert u == b, 'unpack(pack(b)) == b'
	return p
}

fn test_an_address_is_stored_as_its_32_bytes() {
	b := 'D\t${dpk_addr_a}\t${dpk_hex_b}\n'.bytes()
	p := dpk_round(b)
	// D \t FE 01 <32> \t FE 02 <32> \n
	assert p.len == 1 + 1 + 34 + 1 + 34 + 1
	assert p[2] == digest_pack_escape && p[3] == 1
	assert p[37] == digest_pack_escape && p[38] == 2
	assert p[4..36].hex() == dpk_addr_a[9..]
	assert p[39..71].hex() == dpk_hex_b
}

fn test_nothing_to_pack_answers_none() {
	for s in ['', 'reaction-payload-1', 'sha2-256:abc', 'SHA2-256:' + dpk_hex_b.to_upper(),
		dpk_hex_b[..63]] {
		assert digest_pack(s.bytes()) == none, s
	}
	// a 0xFE byte with no digest beside it stays as it is (escaping it would grow the bytes)
	assert digest_pack([u8(1), 0xfe, 2]) == none
}

fn test_literal_fe_bytes_and_long_hex_runs_round_trip() {
	mut b := []u8{}
	b << u8(0xfe)
	b << dpk_addr_a.bytes()
	b << u8(0xfe)
	b << u8(0x01) // FE 01 as literal bytes in the input
	b << (dpk_hex_b + dpk_hex_b + 'abc').bytes() // 131 hex digits: two runs packed, 3 left
	b << 'sha2-256:'.bytes()
	b << (dpk_hex_b + 'ff').bytes() // an address followed by more hex digits
	b << dpk_addr_a[..72].bytes() // an address cut one digit short: 63 digits, not packed
	p := dpk_round(b)
	assert p.len < b.len
	// an address inside a longer hex run, and a run that begins mid-text
	dpk_round('x${dpk_hex_b}${dpk_hex_b}y'.bytes())
	dpk_round('sha2-256:sha2-256:${dpk_hex_b}'.bytes())
	dpk_round('${dpk_hex_b[..10]}sha2-256:${dpk_hex_b}'.bytes())
}

fn test_random_bytes_round_trip() {
	mut seed := u32(0x9e3779b9)
	for n in [0, 1, 7, 64, 73, 200, 1000, 5000] {
		for round in 0 .. 20 {
			mut b := []u8{cap: n + 200}
			for _ in 0 .. n {
				seed = seed * 1664525 + 1013904223
				b << u8(seed >> 24)
			}
			// splice digests and escapes at random places
			if round % 2 == 0 {
				b << dpk_addr_a.bytes()
				b << u8(0xfe)
				b << dpk_hex_b.bytes()
			}
			dpk_round(b)
		}
	}
}

fn test_malformed_escapes_fail_closed() {
	for bad in [[u8(0xfe)], [u8(0x41), 0xfe, 0x03], [u8(0xfe), 0x01, 0x00], [u8(0xfe), 0x02]] {
		if _ := digest_unpack(bad) {
			assert false, 'malformed ${bad.hex()} must fail closed'
		}
	}
}

fn test_address_fields() {
	d := address_digest(dpk_addr_a) or { panic('an address') }
	assert d.hex() == dpk_addr_a[9..]
	assert address_of_digest(d, 0) == dpk_addr_a
	assert address_digest(dpk_hex_b) == none
	assert address_digest(dpk_addr_a + '0') == none
	assert address_digest(dpk_addr_a.to_upper()) == none
	assert address_cmp(d, 0, dpk_addr_a) == 0
	assert address_cmp(d, 0, dpk_addr_a[..72]) > 0
	assert address_cmp(d, 0, dpk_addr_a + '0') < 0
	assert address_cmp(d, 0, 'sha2-256:0') > 0
	assert address_cmp(d, 0, 'sha2-256:9') < 0
	assert address_cmp(d, 0, 'a') > 0
	assert address_cmp(d, 0, 'z') < 0
}

// a pack's packed entries: v3 on disk, the payload stored shorter, the read
// answering the exact canonical bytes and verifying them against doc_hash.
fn test_a_pack_stores_digest_payloads_packed() {
	dir := os.join_path(os.temp_dir(), 'cx_dpk_pack_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'p.cxpack')
	env := '[entry [prev-hash "${dpk_addr_a}"] [payload "${dpk_addr_a}"]]'.bytes()
	plain := 'reaction-payload-1'.bytes()
	write_pack(path, [env, plain]) or { panic(err) }
	data := os.read_bytes(path) or { panic(err) }
	assert read_u16(data, 8) == pack_version_packed, 'an unkeyed pack is written as version 3'
	r := open_pack(path) or { panic(err) }
	defer {
		r.close()
	}
	assert (r.get(object_name(env)) or { []u8{} }) == env
	assert (r.get(object_name(plain)) or { []u8{} }) == plain
	// the first entry is the envelope: flag bit 3, stored 2 x 39 bytes shorter
	assert data[header_size + 5] & pack_entry_packed != 0
	assert int(read_u32(data, header_size + 40)) == env.len - 2 * 39
	// the second holds no digest: stored as it is
	second := header_size + int(read_u32(data, header_size))
	assert data[second + 5] & pack_entry_packed == 0
	assert int(read_u32(data, second + 40)) == plain.len
}

fn test_the_always_packed_form() {
	for b in ['', 'plain text', 'D\t${dpk_addr_a}\t${dpk_hex_b}\n'].map(it.bytes()) {
		assert (digest_unpack(digest_pack_form(b)) or { panic(err) }) == b
	}
	b := [u8(1), 0xfe, 2]
	f := digest_pack_form(b)
	assert f == [u8(1), 0xfe, 0, 2]
	assert (digest_unpack(f) or { panic(err) }) == b
}
