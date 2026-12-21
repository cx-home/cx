module cxstore

#include "@DIR/crc32_ieee.h"

fn C.cx_crc32_ieee_has_hw() int
fn C.cx_crc32_ieee_hw(p &u8, n usize) u32
fn C.cx_crc32_ieee_hw_more(crc0 u32, p &u8, n usize) u32

// crc32_ieee_hw — the build targets the ARMv8 CRC32 instructions
const crc32_ieee_hw = C.cx_crc32_ieee_has_hw() == 1

// crc32_ieee_tab — the slicing-by-8 tables, 8 × 256 words: row 0 is the
// byte-at-a-time table, row k the CRC of a byte followed by k zero bytes
const crc32_ieee_tab = crc32_ieee_tables()

// crc32_ieee answers the CRC-32 of `b` (IEEE 802.3: reflected polynomial
// 0xEDB88320, initial value and final xor 0xFFFFFFFF; "123456789" checks to
// 0xCBF43926), the value hash.crc32.sum answers, bit for bit. Every block
// and trailer CRC the store writes or checks goes through it
// (cx-platform-store#17, store.md §10.1): a checkpoint seals its refs level and
// lineage segment block by block, and a byte-at-a-time table loop was the
// largest single cost of a bulk load's checkpoints. The ARMv8 CRC32
// instructions take eight bytes a step where the build targets them; elsewhere
// a slicing-by-8 table loop does.
pub fn crc32_ieee(b []u8) u32 {
	if b.len == 0 {
		return 0
	}
	if crc32_ieee_hw {
		return C.cx_crc32_ieee_hw(unsafe { &b[0] }, usize(b.len))
	}
	return crc32_ieee_soft(b)
}

// crc32_ieee_more — the CRC-32 of a message whose leading bytes had CRC `crc0`
// (crc32_ieee of them), continued over `b`: crc32_ieee(a + b) is
// crc32_ieee_more(crc32_ieee(a), b). A record whose body is written from where
// it lies, not copied into the flush's buffer, is checked so
// (https://github.com/cx-home/cx-platform-store/issues/197).
pub fn crc32_ieee_more(crc0 u32, b []u8) u32 {
	if b.len == 0 {
		return crc0
	}
	if crc32_ieee_hw {
		return C.cx_crc32_ieee_hw_more(crc0, unsafe { &b[0] }, usize(b.len))
	}
	return crc32_ieee_soft_more(crc0, b)
}

// crc32_ieee_soft — the table-driven CRC-32, eight bytes a step
fn crc32_ieee_soft(b []u8) u32 {
	return crc32_ieee_soft_more(0, b)
}

@[direct_array_access]
fn crc32_ieee_soft_more(crc0 u32, b []u8) u32 {
	t := crc32_ieee_tab
	mut crc := ~crc0
	mut i := 0
	for i + 8 <= b.len {
		lo := crc ^ (u32(b[i]) | (u32(b[i + 1]) << 8) | (u32(b[i + 2]) << 16) | (u32(b[i + 3]) << 24))
		hi := u32(b[i + 4]) | (u32(b[i + 5]) << 8) | (u32(b[i + 6]) << 16) | (u32(b[i + 7]) << 24)
		crc = t[7 * 256 + int(lo & 0xff)] ^ t[6 * 256 + int((lo >> 8) & 0xff)] ^ t[5 * 256 +
			int((lo >> 16) & 0xff)] ^ t[4 * 256 + int(lo >> 24)] ^ t[3 * 256 + int(hi & 0xff)] ^ t[2 * 256 +
			int((hi >> 8) & 0xff)] ^ t[256 + int((hi >> 16) & 0xff)] ^ t[int(hi >> 24)]
		i += 8
	}
	for i < b.len {
		crc = t[int((crc ^ u32(b[i])) & 0xff)] ^ (crc >> 8)
		i++
	}
	return ~crc
}

fn crc32_ieee_tables() []u32 {
	mut t := []u32{len: 8 * 256}
	for i in 0 .. 256 {
		mut c := u32(i)
		for _ in 0 .. 8 {
			c = if c & 1 == 1 { (c >> 1) ^ u32(0xEDB88320) } else { c >> 1 }
		}
		t[i] = c
	}
	for k in 1 .. 8 {
		for i in 0 .. 256 {
			p := t[(k - 1) * 256 + i]
			t[k * 256 + i] = (p >> 8) ^ t[int(p & 0xff)]
		}
	}
	return t
}
