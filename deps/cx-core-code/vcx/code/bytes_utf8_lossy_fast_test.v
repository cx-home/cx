module code

// bytes_utf8_lossy_fast_test.v — https://github.com/cx-home/cx-core-code/issues/369
// (https://github.com/cx-home/cx-platform-net/issues/33's row): once the http
// client read a 50 MB body in ~0.25 s, `$bytes-to-string-utf8-lossy` of that
// body took 172 ms on the release build — utf8_lossy pushed every byte with
// its own `out << c0`. An ASCII run is copied as one block now.
//   a — 50 MB of ASCII decodes, bytes unchanged, in under 250 ms
//   b — the decode equals the byte-at-a-time reference (the loop as it was) on
//       every edge: multi-byte sequences, overlong / surrogate / truncated /
//       stray continuation bytes, each placed at every offset across an
//       8-byte boundary inside ASCII runs
import time

const lf_budget_ms = i64(250)

// lf_reference — utf8_lossy as it was before cx-core-code#369, byte for byte.
fn lf_reference(b []u8) string {
	replacement := [u8(0xEF), 0xBF, 0xBD]
	mut out := []u8{cap: b.len}
	mut i := 0
	for i < b.len {
		c0 := b[i]
		if c0 < 0x80 {
			out << c0
			i++
			continue
		}
		mut size := 0
		mut cp := u32(0)
		mut min := u32(0)
		if c0 & 0xE0 == 0xC0 {
			size = 2
			cp = u32(c0 & 0x1F)
			min = 0x80
		} else if c0 & 0xF0 == 0xE0 {
			size = 3
			cp = u32(c0 & 0x0F)
			min = 0x800
		} else if c0 & 0xF8 == 0xF0 {
			size = 4
			cp = u32(c0 & 0x07)
			min = 0x10000
		} else {
			out << replacement
			i++
			continue
		}
		if i + size > b.len {
			out << replacement
			i++
			continue
		}
		mut valid := true
		for k in 1 .. size {
			cc := b[i + k]
			if cc & 0xC0 != 0x80 {
				valid = false
				break
			}
			cp = (cp << 6) | u32(cc & 0x3F)
		}
		if !valid || cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
			out << replacement
			i++
			continue
		}
		for k in 0 .. size {
			out << b[i + k]
		}
		i += size
	}
	return out.bytestr()
}

fn test_lf_a_50mb_ascii_under_250ms() {
	mut b := []u8{len: 50 * 1000 * 1000}
	for i in 0 .. b.len {
		b[i] = u8(` ` + (i % 90))
	}
	t0 := time.ticks()
	s := utf8_lossy(b)
	ms := time.ticks() - t0
	ok := s.len == b.len && s.bytes() == b
	eprintln('LF ROW a 50MB ascii ${if ok && ms < lf_budget_ms { 'GREEN' } else { 'RED' }} want ${b.len} bytes unchanged in < ${lf_budget_ms} ms, got ${s.len} bytes${if ok { '' } else { ' (differ)' }} in ${ms} ms')
	assert ok && ms < lf_budget_ms
}

fn test_lf_b_edges_equal_the_reference() {
	pieces := [
		[u8(0xC3), 0xA9], // é
		[u8(0xE2), 0x82, 0xAC], // €
		[u8(0xF0), 0x9F, 0x98, 0x80], // 😀
		[u8(0xC0), 0x80], // overlong
		[u8(0xED), 0xA0, 0x80], // surrogate
		[u8(0xF4), 0x90, 0x80, 0x80], // above U+10FFFF
		[u8(0x80)], // stray continuation
		[u8(0xFF)], // never a lead byte
		[u8(0xE2), 0x82], // truncated, then ASCII
		[u8(0xC3)], // truncated at the end (when last)
		[u8(0x7F)], // the last ASCII byte
	]
	mut bad := 0
	mut rows := 0
	for p in pieces {
		for pre in 0 .. 18 {
			for post in [0, 1, 7, 8, 9, 17] {
				mut b := []u8{}
				for k in 0 .. pre {
					b << u8(`a` + k % 26)
				}
				b << p
				for k in 0 .. post {
					b << u8(`A` + k % 26)
				}
				rows++
				if utf8_lossy(b) != lf_reference(b) {
					bad++
					if bad <= 5 {
						eprintln('LF ROW b differs on ${b.hex()}: got ${utf8_lossy(b).bytes().hex()} want ${lf_reference(b).bytes().hex()}')
					}
				}
			}
		}
	}
	eprintln('LF ROW b edges ${if bad == 0 { 'GREEN' } else { 'RED' }} ${rows - bad} of ${rows} equal the reference')
	assert bad == 0
}
