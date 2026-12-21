// journal_sha256_sw_55_test.v — https://github.com/cx-home/cx-platform-connector/issues/55 P2
// step 3 (pc55-p2b): the portable SHA-256 block the laned writers take where the ARMv8 step is
// absent (x86_64) answers crypto.sha256's digest over the same padded text, at every length
// around a block's edges.
module store

import crypto.sha256

fn sw_digest(msg []u8) []u8 {
	mut b := msg.clone()
	b << u8(0x80)
	for b.len % 64 != 56 {
		b << u8(0)
	}
	bits := u64(msg.len) << 3
	for sh := 56; sh >= 0; sh -= 8 {
		b << u8(bits >> u64(sh))
	}
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	unsafe { jrn_sha256_blocks_sw(&st[0], &b[0], b.len / 64) }
	mut out := []u8{cap: 32}
	for x in st {
		out << u8(x >> 24)
		out << u8(x >> 16)
		out << u8(x >> 8)
		out << u8(x)
	}
	return out
}

fn test_the_portable_block_is_sha256_55() {
	for n in [0, 1, 3, 55, 56, 57, 63, 64, 65, 119, 120, 128, 342, 1000, 1024, 8192] {
		mut msg := []u8{len: n}
		for i in 0 .. n {
			msg[i] = u8((i * 131 + 7) % 251)
		}
		want := sha256.sum256(msg)
		assert sw_digest(msg) == want, 'length ${n}'
	}
	// and through the writers' entry point (ARMv8 where present, else the portable block)
	msg := '[entry-canonical seq=1]\n'.bytes()
	mut b := msg.clone()
	b << u8(0x80)
	for b.len % 64 != 56 {
		b << u8(0)
	}
	for sh := 56; sh >= 0; sh -= 8 {
		b << u8((u64(msg.len) << 3) >> u64(sh))
	}
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	assert unsafe { jrn_sha256_blocks(&st[0], &b[0], usize(b.len / 64)) }
	assert u8(st[0] >> 24) == sha256.sum256(msg)[0]
}
