module cxstore

import math.bits

#include "@DIR/object_name_sha256.h"

fn C.cx_sha256_has_hw() int
fn C.cx_sha256_blocks_hw(h &u32, p &u8, nb usize)

// object_name_sha256.v — SHA-256 (FIPS 180-4) over fixed arrays for
// object_name (cx-platform-store#60 cut 11): vlib's crypto.sha256 digest
// keeps its state in heap arrays and copies itself to finish, ~366 B to name
// one object; this one keeps its state and schedule on the stack and
// allocates only the 32-byte name. Byte for byte vlib's sum256
// (pack_object_name_alloc_60_test).

const name_k = [u32(0x428a2f98), 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
	0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
	0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa,
	0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
	0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb,
	0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624,
	0xf40e3585, 0x106aa070, 0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
	0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb,
	0xbef9a3f7, 0xc67178f2]!

// name_block — one 64-byte block at `p` into the state `h`
@[direct_array_access]
fn name_block(mut h [8]u32, p &u8) {
	mut w := [64]u32{}
	for t in 0 .. 16 {
		unsafe {
			w[t] = (u32(p[4 * t]) << 24) | (u32(p[4 * t + 1]) << 16) | (u32(p[4 * t + 2]) << 8) | u32(p[
				4 * t + 3])
		}
	}
	for t in 16 .. 64 {
		v1 := w[t - 2]
		s1 := bits.rotate_left_32(v1, -17) ^ bits.rotate_left_32(v1, -19) ^ (v1 >> 10)
		v2 := w[t - 15]
		s0 := bits.rotate_left_32(v2, -7) ^ bits.rotate_left_32(v2, -18) ^ (v2 >> 3)
		w[t] = s1 + w[t - 7] + s0 + w[t - 16]
	}
	mut a := h[0]
	mut b := h[1]
	mut c := h[2]
	mut d := h[3]
	mut e := h[4]
	mut f := h[5]
	mut g := h[6]
	mut hh := h[7]
	for t in 0 .. 64 {
		t1 := hh + (bits.rotate_left_32(e, -6) ^ bits.rotate_left_32(e, -11) ^ bits.rotate_left_32(e,
			-25)) + ((e & f) ^ (~e & g)) + name_k[t] + w[t]
		t2 := (bits.rotate_left_32(a, -2) ^ bits.rotate_left_32(a, -13) ^ bits.rotate_left_32(a, -22)) +
			((a & b) ^ (a & c) ^ (b & c))
		hh = g
		g = f
		f = e
		e = d + t1
		d = c
		c = b
		b = a
		a = t1 + t2
	}
	h[0] += a
	h[1] += b
	h[2] += c
	h[3] += d
	h[4] += e
	h[5] += f
	h[6] += g
	h[7] += hh
}

// name_hw — the CPU has SHA-256 instructions this build can take (ARMv8 SHA2,
// x86-64 SHA-NI; object_name_sha256.h): read once
const name_hw = C.cx_sha256_has_hw() == 1

// object_name_state — the SHA-256 of `payload` as its eight state words, into `h`
fn object_name_state(payload []u8, mut h [8]u32) {
	object_name_state_with(payload, mut h, name_hw)
}

// object_name_state_with — the same, with the CPU's SHA rounds when `hw`
// (https://github.com/cx-home/cx-private/issues/2106 R2 L2: the software
// rounds were a third of a journal fold, every read re-hashes its object)
@[direct_array_access]
fn object_name_state_with(payload []u8, mut h [8]u32, hw bool) {
	h[0] = 0x6a09e667
	h[1] = 0xbb67ae85
	h[2] = 0x3c6ef372
	h[3] = 0xa54ff53a
	h[4] = 0x510e527f
	h[5] = 0x9b05688c
	h[6] = 0x1f83d9ab
	h[7] = 0x5be0cd19
	n := payload.len
	mut i := 0
	if hw && n >= 64 {
		i = n & ~63
		C.cx_sha256_blocks_hw(&h[0], unsafe { &u8(payload.data) }, usize(i >> 6))
	}
	for i + 64 <= n {
		name_block(mut h, unsafe { &u8(payload.data) + i })
		i += 64
	}
	mut tail := [128]u8{}
	rem := n - i
	for j in 0 .. rem {
		tail[j] = payload[i + j]
	}
	tail[rem] = 0x80
	tlen := if rem < 56 { 64 } else { 128 }
	nbits := u64(n) * 8
	for j in 0 .. 8 {
		tail[tlen - 1 - j] = u8(nbits >> (8 * j))
	}
	if hw {
		C.cx_sha256_blocks_hw(&h[0], &tail[0], usize(tlen >> 6))
		return
	}
	name_block(mut h, &tail[0])
	if tlen == 128 {
		name_block(mut h, &tail[64])
	}
}

// object_name_sum — SHA-256 of `payload`; only the returned 32 bytes are allocated
@[direct_array_access]
fn object_name_sum(payload []u8) []u8 {
	mut h := [8]u32{}
	object_name_state(payload, mut h)
	mut out := []u8{len: 32}
	for j in 0 .. 8 {
		out[4 * j] = u8(h[j] >> 24)
		out[4 * j + 1] = u8(h[j] >> 16)
		out[4 * j + 2] = u8(h[j] >> 8)
		out[4 * j + 3] = u8(h[j])
	}
	return out
}

// sha256_tag_address — `tag`, a colon and the lowercase hex of the SHA-256 of
// `data`, as one string (the Tier-1 address form cx's node lane writes), over the
// CPU's SHA rounds where it has them (cx-private#2037 P31X S4: a journal entry's
// address; vlib's sum256 allocated its state and checksum)
@[direct_array_access]
pub fn sha256_tag_address(tag string, data []u8) string {
	mut h := [8]u32{}
	object_name_state(data, mut h)
	n := tag.len + 1 + 64
	unsafe {
		mut buf := malloc_noscan(n + 1)
		vmemcpy(buf, tag.str, tag.len)
		buf[tag.len] = `:`
		mut j := tag.len + 1
		for w in 0 .. 8 {
			x := h[w]
			for sh := 28; sh >= 0; sh -= 4 {
				buf[j] = '0123456789abcdef'[(x >> u32(sh)) & 15]
				j++
			}
		}
		buf[n] = 0
		return tos(buf, n)
	}
}

// object_name_is — whether `want` is the SHA-256 name of `payload`, with
// nothing allocated: a pack read's self-verify (cx-platform-store#61; it was
// vlib's sum256, ~400 B a get)
@[direct_array_access]
fn object_name_is(payload []u8, want []u8) bool {
	if want.len != 32 {
		return false
	}
	mut h := [8]u32{}
	object_name_state(payload, mut h)
	for j in 0 .. 8 {
		if want[4 * j] != u8(h[j] >> 24) || want[4 * j + 1] != u8(h[j] >> 16)
			|| want[4 * j + 2] != u8(h[j] >> 8) || want[4 * j + 3] != u8(h[j]) {
			return false
		}
	}
	return true
}

// object_name_hw_used — whether object_name takes the CPU's SHA rounds
fn object_name_hw_used() bool {
	return name_hw
}

// object_name_soft — SHA-256 of `payload` with the software rounds only (the
// hw path's parity and speed reference, pack_object_name_hw_2106_test)
@[direct_array_access]
fn object_name_soft(payload []u8) []u8 {
	mut h := [8]u32{}
	object_name_state_with(payload, mut h, false)
	mut out := []u8{len: 32}
	for j in 0 .. 8 {
		out[4 * j] = u8(h[j] >> 24)
		out[4 * j + 1] = u8(h[j] >> 16)
		out[4 * j + 2] = u8(h[j] >> 8)
		out[4 * j + 3] = u8(h[j])
	}
	return out
}
