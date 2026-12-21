module cx

import crypto.sha256

// NhSha256 has two block functions: the portable one and, where the build has
// the CPU's SHA-2 instructions (nh_sha256_hw.h), the hardware one
// (https://github.com/cx-home/cx-platform-connector/issues/55 F1). A state with
// `soft` set keeps the portable one. Both answer crypto.sha256's digest for
// every length 0..300 (the padding edges inside), for a long text written
// whole (the hardware form takes every whole block in one call) and in uneven
// pieces (blocks through the 64-byte carry), on every target.
fn nhw_hex(d &NhSha256) string {
	mut out := []u8{cap: 32}
	for w in 0 .. 8 {
		x := d.h[w]
		out << u8(x >> 24)
		out << u8(x >> 16)
		out << u8(x >> 8)
		out << u8(x)
	}
	return out.hex()
}

fn nhw_digest(soft bool, data []u8, piece int) string {
	mut d := NhSha256{
		soft: soft
	}
	d.reset()
	mut i := 0
	mut k := piece
	for i < data.len {
		n := if piece == 0 || i + k > data.len { data.len - i } else { k }
		d.write(unsafe { &data[i] }, n)
		i += n
		k = (k * 7 + 3) % 211 + 1
	}
	d.finish()
	return nhw_hex(d)
}

fn test_both_block_functions_answer_crypto_sha256() {
	mut big := []u8{len: 200003}
	for i in 0 .. big.len {
		big[i] = u8((i * 197 + (i >> 5) + 11) & 0xff)
	}
	for n in 0 .. 301 {
		want := sha256.sum256(big[..n]).hex()
		assert nhw_digest(true, big[..n], 0) == want, 'portable, length ${n}'
		assert nhw_digest(false, big[..n], 0) == want, 'this build\'s, length ${n}'
	}
	want := sha256.sum256(big).hex()
	for piece in [0, 1, 63, 64, 65, 200] {
		assert nhw_digest(true, big, piece) == want, 'portable, pieces from ${piece}'
		assert nhw_digest(false, big, piece) == want, 'this build\'s, pieces from ${piece}'
	}
	// an offset start: the hardware form reads unaligned bytes
	for off in 1 .. 9 {
		w2 := sha256.sum256(big[off..off + 4096 + off]).hex()
		assert nhw_digest(false, big[off..off + 4096 + off], 0) == w2, 'offset ${off}'
	}
}

// every Apple arm64 build has the instructions: the hardware form is the one
// that runs there (a build that lost it would pass the test above on the
// portable form alone)
fn test_an_apple_arm64_build_runs_the_hardware_block() {
	$if macos && arm64 {
		$if !tinyc {
			assert nh_sha256_hw, 'this build hashes on the portable block'
		}
	}
}
