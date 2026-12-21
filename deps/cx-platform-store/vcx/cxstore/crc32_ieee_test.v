module cxstore

import hash.crc32
import rand

// store.md §10.1 checks every image block, footer block and log record by its
// CRC-32 (IEEE 802.3). crc32_ieee is that function, whichever path computes
// it: the check value, every length and alignment, and the value hash.crc32
// answers, for the hardware path and the table path alike.

fn test_the_check_value() {
	assert crc32_ieee('123456789'.bytes()) == u32(0xCBF43926)
	assert crc32_ieee_soft('123456789'.bytes()) == u32(0xCBF43926)
	assert crc32_ieee([]u8{}) == 0
	assert crc32_ieee_soft([]u8{}) == 0
}

fn test_every_length_and_alignment_answers_the_standard_crc() {
	rand.seed([u32(17), 29])
	buf := rand.bytes(4096 + 64) or { panic(err) }
	for off in 0 .. 9 {
		for n in 0 .. 600 {
			b := buf[off..off + n]
			want := crc32.sum(b)
			assert crc32_ieee(b) == want, 'off ${off} len ${n}'
			assert crc32_ieee_soft(b) == want, 'soft: off ${off} len ${n}'
		}
	}
	// whole 4 KiB and 64 KiB blocks, as the images and footers seal them
	big := rand.bytes(65536 * 3 + 5) or { panic(err) }
	for n in [4096, 65536, 65536 * 3, 65536 * 3 + 5] {
		assert crc32_ieee(big[..n]) == crc32.sum(big[..n])
		assert crc32_ieee_soft(big[..n]) == crc32.sum(big[..n])
	}
}

fn test_a_flipped_bit_changes_the_crc() {
	mut b := rand.bytes(65536) or { panic(err) }
	c0 := crc32_ieee(b)
	for at in [0, 7, 8, 31, 32, 4095, 65535] {
		b[at] ^= 0x10
		assert crc32_ieee(b) != c0, 'a flipped bit at ${at} is caught'
		assert crc32_ieee(b) == crc32.sum(b)
		b[at] ^= 0x10
	}
	assert crc32_ieee(b) == c0
}
