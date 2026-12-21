module code

import cx
import encoding.hex
import os

// bytes_image_cost_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// reads its 254 MB input a 1 MiB chunk at a time): a bytes value's one in-memory form is its `0x…`
// image (cx-core-code#77), so [$io:read-bytes] encodes every chunk and [$bytes:to-string-utf8]
// decodes it again. Both were a function call a byte: bytes_image wrote the image through
// array_set (a memmove a digit) and bytes_image_octets went through encoding.hex's decode (a copy
// of the image's digits, then char2nibble and an array push a byte), and to-string-utf8 copied the
// octets once more into its string. Native box-2 sample of a read-bytes + to-string-utf8 loop over
// in25m: hex decode 56 %, bytes_image 38 % of 2,283 samples; 2.88 s against Go's whole program's 0.21.

// the octets of every byte value, then some text
fn bic_octets(n int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8((i * 7 + i / 256) & 0xff)
	}
	return b
}

fn bic_text(n int) []u8 {
	line := 'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGGGAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAG\n'
	mut b := []u8{cap: n + line.len}
	for b.len < n {
		b << line.bytes()
	}
	return b[..n]
}

// the reference image: two table digits a byte written through a pointer — the cost the image needs
fn bic_ref_image(buf []u8) string {
	n := 2 * buf.len + 2
	mut p := unsafe { malloc_noscan(n + 1) }
	unsafe {
		p[0] = `0`
		p[1] = `x`
		for i in 0 .. buf.len {
			b := buf[i]
			p[2 + 2 * i] = '0123456789abcdef'[b >> 4]
			p[3 + 2 * i] = '0123456789abcdef'[b & 0x0f]
		}
		p[n] = 0
		return tos(p, n)
	}
}

fn bic_err_code(n cx.Node) string {
	if n.is_element() && n.element_head().name == 'err' {
		for a in n.element().attrs {
			if a.name == 'code' && a.value.is_string() {
				return a.value.string_value()
			}
		}
	}
	return ''
}

// the processor instructions of one call of F: the fewest of three calls, so a collection or a
// helper thread that ran inside one call is not counted. A count does not move with the load of the
// box as wall time does (https://github.com/cx-home/cx-core-code/issues/458: decode 405 ms against
// 153 ms, 2.65 against the bar of 2.5, in a merge gate beside eleven other test files). -1 where the
// system gives no count.
fn bic_min_instr(f fn () int) i64 {
	mut best := i64(max_i64)
	for _ in 0 .. 3 {
		c0 := C.cx_perf_instructions()
		f()
		c1 := C.cx_perf_instructions()
		if c0 < 0 || c1 < 0 {
			return -1
		}
		if c1 - c0 < best {
			best = c1 - c0
		}
	}
	return best
}

// the image as it was: each digit stored through the array (a call and a memmove a digit)
fn bic_old_image(buf []u8) string {
	mut img := []u8{len: 2 * buf.len + 2}
	img[0] = `0`
	img[1] = `x`
	mut j := 2
	for b in buf {
		img[j] = bytes_hex_lower[b >> 4]
		img[j + 1] = bytes_hex_lower[b & 0x0f]
		j += 2
	}
	return img.bytestr()
}

// the decode as it was: a copy of the digits, then a call a digit and a push a byte
fn bic_old_octets(img string) []u8 {
	return hex.decode(img[2..]) or { []u8{} }
}

// GOT (a call over B's octets) stays within 1.5x the reference image loop's instructions, and OLD
// (the form it replaced, over SMALL's) does not: a bar the old form met would hold nothing. Read on
// box-2 (arm64, the test build): bytes_image 0.33x, its old form 2.45x; bytes_image_octets 0.86x, its
// old form 4.55x; each the same to 1 % from run to run. (The wall-time bar was 2.5x; counted, the
// old image would have met it.)
fn bic_within_table_loop(what string, b []u8, got fn () int, small []u8, old fn () int) {
	g := bic_min_instr(got)
	r := bic_min_instr(fn [b] () int {
		return bic_ref_image(b).len
	})
	o := bic_min_instr(old)
	rs := bic_min_instr(fn [small] () int {
		return bic_ref_image(small).len
	})
	if g < 0 || r < 0 || o < 0 || rs < 0 {
		eprintln('SKIP ${what}: this system gives no instruction count')
		return
	}
	eprintln('${what}: ${f64(g) / b.len:.1f} instructions an octet, the table loop ${f64(r) / b.len:.1f} (${f64(g) / r:.3f}x), the old form ${f64(o) / small.len:.1f} (${f64(o) / rs:.3f}x)')
	assert g <= r * 3 / 2, '${what} of ${b.len} octets: ${g} instructions against the table loop ${r}'
	assert o > rs * 3 / 2, 'the old form of ${what} met the bar: ${o} instructions against the table loop ${rs}'
}

fn test_image_and_octets_answer_as_before() {
	for n in [0, 1, 2, 3, 15, 16, 17, 255, 256, 4097] {
		b := bic_octets(n)
		img := bytes_image(b)
		assert img == '0x' + b.hex(), 'image of ${n} octets'
		assert (bytes_image_octets(img) or { []u8{len: 1, init: 9} }) == b, 'octets of ${n}'
		assert (bytes_image_octets(img.to_upper()) or { []u8{len: 1, init: 9} }) == b, 'upper-case image of ${n}'
	}
	for bad in ['', '0', 'x0', '0x0', '0x0g', '0xg0', '0x 0', '1x00', '0x00z0', '0x0:', '0x/0', '0x0G', '0x@0'] {
		if got := bytes_image_octets(bad) {
			assert false, 'not an image: ${bad} answered ${got}'
		}
	}
	assert (bytes_image_octets('0X0a') or { []u8{} }) == [u8(10)]
}

fn test_to_string_utf8_answers_as_before() {
	for s in ['', 'a', 'ACGT\n', 'héllo wörld', 'ﬁ straße'] {
		got := bytes_stdlib_builtin('bytes-to-string-utf8', [bytes_node(s.bytes())]) or { panic('no answer') }
		assert got.is_scalar_node() && got.scalar_value().string_value() == s, 'to-string-utf8 ${s}'
	}
	for bad in [[u8(0xff)], [u8(`a`), 0xc3], [u8(0xed), 0xa0, 0x80]] {
		got := bytes_stdlib_builtin('bytes-to-string-utf8', [bytes_node(bad)]) or { panic('no answer') }
		assert bic_err_code(got) == 'cx-err:CXER2303', 'invalid UTF-8 ${bad}: ${got}'
	}
}

// the bar: the image of 16 MiB takes no more than 1.5x the instructions of the reference
// two-digits-a-byte loop (before: a function call and a memmove a digit)
fn test_image_costs_a_table_loop() {
	b := bic_octets(16 * 1024 * 1024)
	small := bic_octets(1024 * 1024)
	bic_within_table_loop('bytes_image', b, fn [b] () int {
		return bytes_image(b).len
	}, small, fn [small] () int {
		return bic_old_image(small).len
	})
}

// the bar: decoding a 16 MiB image takes no more than 1.5x the instructions of the reference image
// loop above (before: a copy of the digits, then a call a digit)
fn test_octets_cost_a_table_loop() {
	b := bic_octets(16 * 1024 * 1024)
	img := bytes_image(b)
	small := bic_octets(1024 * 1024)
	old_img := bytes_image(small)
	bic_within_table_loop('bytes_image_octets', b, fn [img] () int {
		return (bytes_image_octets(img) or { []u8{} }).len
	}, small, fn [old_img] () int {
		return bic_old_octets(old_img).len
	})
}

fn bic_allocated(f fn () int) (u64, int) {
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := f()
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'a collection ran while measuring'
	return u64(after - before), n
}

// the bar: to-string-utf8 of 4 MiB of text allocates its string once — under 1.25x its length
// (before: the image's digits copied, the octets, then the string copied from them: ~4x)
fn test_to_string_utf8_allocates_its_string_once() {
	t := bic_text(4 * 1024 * 1024)
	v := bytes_node(t)
	a, n := bic_allocated(fn [v] () int {
		got := bytes_stdlib_builtin('bytes-to-string-utf8', [v]) or { return -1 }
		return got.scalar_value().string_value().len
	})
	assert n == t.len
	assert a < u64(t.len) * 5 / 4, 'to-string-utf8 of ${t.len} bytes allocated ${a}'
}

// the bar: read-bytes of 4 MiB allocates the octets it read once — under 1.25x their length — and
// no image: the value holds the octets (https://github.com/cx-home/cx-private/issues/2052; before:
// the image, two digits a byte, 2x; before that the read buffer, then the image: 3x). The image
// is rendered when a reader asks for the string, and is the image as before.
fn test_read_bytes_allocates_its_octets_once() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx-bytes-image-cost-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'in.fa')
	t := bic_text(4 * 1024 * 1024)
	os.write_file_array(path, t) or { panic(err) }
	h := io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string('r')]) or { panic('io-open answered nothing') }
	mut held := [cx.mk_null()]
	a, n := bic_allocated(fn [h, mut held] () int {
		got := io_stdlib_builtin('io-read-bytes', [h, cx.mk_int(4 * 1024 * 1024)]) or { return -1 }
		held[0] = got
		return (got.bytes_octets() or { '' }).len
	})
	assert n == t.len, 'read-bytes of ${t.len} bytes holds ${n} octets'
	assert a < u64(t.len) * 5 / 4, 'read-bytes of ${t.len} bytes allocated ${a}'
	assert held[0].scalar_value().string_value().len == 2 * t.len + 2
	// the image reads back as the file's octets; a short read (the rest, then the end) answers what was there
	img := bytes_image(t)
	h2 := io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string('r')]) or { panic('io-open answered nothing') }
	r1 := io_stdlib_builtin('io-read-bytes', [h2, cx.mk_int(1000)]) or { panic('no answer') }
	r2 := io_stdlib_builtin('io-read-bytes', [h2, cx.mk_int(8 * 1024 * 1024)]) or { panic('no answer') }
	r3 := io_stdlib_builtin('io-read-bytes', [h2, cx.mk_int(16)]) or { panic('no answer') }
	assert r1.scalar_value().string_value() == img[..2002]
	assert r2.scalar_value().string_value() == '0x' + img[2002..]
	assert r3.scalar_value().string_value() == '0x'
	io_stdlib_builtin('io-close', [h]) or {}
	io_stdlib_builtin('io-close', [h2]) or {}
	os.rmdir_all(dir) or {}
}
