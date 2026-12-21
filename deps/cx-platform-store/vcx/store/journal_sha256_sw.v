module store

// journal_sha256_sw.v — https://github.com/cx-home/cx-platform-connector/issues/55 P2 step 3
// (pc55-p2b, RULING 07:42: the x86 numbers too). The laned writers (the entry writer
// JrnRunCanon, the payload writer JrnPayW) hash their padded text with the ARMv8 SHA-256 step
// (v_sha256_block_arm64); on a box without it (x86_64) the step answers 0 and each writer turned
// itself off, so every x86 append took the node lane (~285 K instructions a 1 KB append's entry
// hash, and its kept bytes: 1,055 B an audit record against 628 B on arm64). jrn_sha256_blocks
// takes the same padded blocks and the same state through FIPS 180-4's compression written here
// when the ARMv8 step declines: the same digest, so the same bytes and the same hashes.

fn C.v_sha256_block_arm64(state &u32, data &u8, nblocks usize) int

// jrn_sha256_blocks — `nblocks` 64-byte blocks of `data` into `state` (8 words): the ARMv8 step
// when the box has it, else jrn_sha256_blocks_sw. Always true (the caller's `false` arm is the
// old ARMv8-only answer).
@[inline]
fn jrn_sha256_blocks(state &u32, data &u8, nblocks usize) bool {
	if unsafe { C.v_sha256_block_arm64(state, data, nblocks) } == 1 {
		return true
	}
	jrn_sha256_blocks_sw(state, data, int(nblocks))
	return true
}

const jrn_sha256_k = [u32(0x428a2f98), 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
	0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
	0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa,
	0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
	0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb,
	0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624,
	0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
	0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb,
	0xbef9a3f7, 0xc67178f2]!

@[inline]
fn jrn_rotr(x u32, n u32) u32 {
	return (x >> n) | (x << (32 - n))
}

// jrn_sha256_blocks_sw — FIPS 180-4 §6.2.2 over `nblocks` 64-byte blocks, no allocation
@[direct_array_access]
fn jrn_sha256_blocks_sw(state &u32, data &u8, nblocks int) {
	mut w := [64]u32{}
	unsafe {
		mut h0 := state[0]
		mut h1 := state[1]
		mut h2 := state[2]
		mut h3 := state[3]
		mut h4 := state[4]
		mut h5 := state[5]
		mut h6 := state[6]
		mut h7 := state[7]
		for blk in 0 .. nblocks {
			p := data + blk * 64
			for i in 0 .. 16 {
				w[i] = (u32(p[4 * i]) << 24) | (u32(p[4 * i + 1]) << 16) | (u32(p[4 * i + 2]) << 8) | u32(p[
					4 * i + 3])
			}
			for i in 16 .. 64 {
				v1 := w[i - 2]
				t1 := jrn_rotr(v1, 17) ^ jrn_rotr(v1, 19) ^ (v1 >> 10)
				v2 := w[i - 15]
				t2 := jrn_rotr(v2, 7) ^ jrn_rotr(v2, 18) ^ (v2 >> 3)
				w[i] = t1 + w[i - 7] + t2 + w[i - 16]
			}
			mut a := h0
			mut b := h1
			mut c := h2
			mut d := h3
			mut e := h4
			mut f := h5
			mut g := h6
			mut h := h7
			for i in 0 .. 64 {
				t1 := h + (jrn_rotr(e, 6) ^ jrn_rotr(e, 11) ^ jrn_rotr(e, 25)) + ((e & f) ^ (~e & g)) +
					jrn_sha256_k[i] + w[i]
				t2 := (jrn_rotr(a, 2) ^ jrn_rotr(a, 13) ^ jrn_rotr(a, 22)) + ((a & b) ^ (a & c) ^ (b & c))
				h = g
				g = f
				f = e
				e = d + t1
				d = c
				c = b
				b = a
				a = t1 + t2
			}
			h0 += a
			h1 += b
			h2 += c
			h3 += d
			h4 += e
			h5 += f
			h6 += g
			h7 += h
		}
		state[0] = h0
		state[1] = h1
		state[2] = h2
		state[3] = h3
		state[4] = h4
		state[5] = h5
		state[6] = h6
		state[7] = h7
	}
}
