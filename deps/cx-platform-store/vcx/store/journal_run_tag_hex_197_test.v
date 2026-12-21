module store

import rand
import cx

// https://github.com/cx-home/cx-platform-store/issues/197: jrn_run_tag_of writes
// a state's 64 hex digits by SWAR (jrn_run_hex8), no table. Its answer is the
// tag, ':' and each state word's 8 lowercase digits, most significant first —
// read here against a plain render, for edge words and 20,000 random states,
// and written at a caller's block (`at`) as at its own.

fn tag_hex_plain(st [8]u32) string {
	mut s := cx.cx_default_hash_algo + ':'
	for w in st {
		s += '${w:08x}'
	}
	return s
}

fn test_tag_of_matches_a_plain_render_197() {
	for x in [u32(0), 0xffffffff, 0x0123abcd, 0x9a, 0xa0000000, 0x0000000f, 0x89abcdef,
		0x10101010] {
		assert jrn_run_hex8(x) == tag_hex_word(x)
		st := [x, ~x, x ^ 0x5a5a5a5a, 0, 0xffffffff, x, 1, 0x80000000]!
		assert jrn_run_tag_of(st, unsafe { nil }) == tag_hex_plain(st)
	}
	for _ in 0 .. 20000 {
		mut st := [8]u32{}
		for w in 0 .. 8 {
			st[w] = rand.u32()
		}
		assert jrn_run_tag_of(st, unsafe { nil }) == tag_hex_plain(st)
	}
}

fn test_tag_of_at_a_callers_block_197() {
	st := [u32(0xdeadbeef), 0x01234567, 0x89abcdef, 0xfedcba98, 0x76543210, 0, 0xffffffff,
		0x0f0f0f0f]!
	mut blk := []u8{len: 200, init: 0x55}
	h := jrn_run_tag_of(st, unsafe { &blk[16] })
	assert h == tag_hex_plain(st)
	assert blk[15] == 0x55
	assert blk[16 + h.len] == 0
	assert blk[16 + h.len + 1] == 0x55
}

// tag_hex_word — the 8 digits of `x` as jrn_run_hex8 packs them (first digit in
// the most significant byte)
fn tag_hex_word(x u32) u64 {
	d := '${x:08x}'
	mut v := u64(0)
	for c in d {
		v = (v << 8) | u64(c)
	}
	return v
}
