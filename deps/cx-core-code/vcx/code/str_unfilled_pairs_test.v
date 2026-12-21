module code

import cx

// str_unfilled_pairs_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64: 1,230 ms of user time against Go's
// 130). Every text a 1 MiB chunk became — its image at the read, its octets, its newline strip,
// its reverse, its complement, its joined lines — was a block zero-filled first, then written
// whole (__bzero 132 ms), and the image was written and decoded a table lookup a digit
// (io_read_image 58 ms, bytes_image_octets 124 ms; 170 ms of 450 after the first changes).

fn sup_octets(n int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8((i * 7 + i / 256) & 0xff)
	}
	return b
}

// a block no one has written is its caller's to write whole and read back
fn test_an_unfilled_buffer_holds_what_is_written() {
	for n in [0, 1, 2, 63, 64, 65, 4096, 70_000, 3 * 1024 * 1024] {
		mut p := str_buf_unfilled(n + 1)
		assert !isnil(p)
		unsafe {
			for i in 0 .. n {
				p[i] = u8(i * 13 + 5)
			}
			p[n] = 0
			s := tos(p, n)
			assert s.len == n
			for i in 0 .. n {
				assert s.str[i] == u8(i * 13 + 5), 'byte ${i} of ${n}'
			}
		}
	}
}

// the kernels spell every octet's two digits and read them back, sixteen octets a step and one
// at a time, the digits written over the buffer the octets sit in; a byte that is no hex digit
// anywhere among the digits is refused
fn test_the_kernels_spell_every_octet() {
	lower := '0123456789abcdef'
	for n in [0, 1, 2, 15, 16, 17, 31, 32, 33, 47, 48, 49, 100, 255, 256, 257, 4099] {
		b := sup_octets(n + 3)[3..]
		mut want := []u8{len: 2 * n}
		for i in 0 .. n {
			want[2 * i] = lower[b[i] >> 4]
			want[2 * i + 1] = lower[b[i] & 15]
		}
		// the octets in the tail of the digits' own buffer, as read-bytes holds them
		mut img := []u8{len: 2 * n + 1}
		unsafe {
			vmemcpy(&u8(img.data) + n, b.data, n)
			C.cx_hex_digits(&u8(img.data), &u8(img.data) + n, usize(n))
		}
		assert img[..2 * n] == want, 'digits of ${n} octets'
		mut back := []u8{len: n + 1}
		assert unsafe { C.cx_hex_octets(&u8(back.data), &u8(img.data), usize(n)) } == 0
		assert back[..n] == b, 'octets of ${n}'
		up := img[..2 * n].bytestr().to_upper().bytes()
		assert unsafe { C.cx_hex_octets(&u8(back.data), &u8(up.data), usize(n)) } == 0
		assert back[..n] == b, 'octets of ${n}, upper case'
		if n > 300 {
			continue
		}
		for at in 0 .. 2 * n {
			for bad in [u8(`g`), `G`, `/`, `:`, `@`, 0x60, ` `, 0, 0xff, `x`, 0xb1] {
				mut d := img[..2 * n].clone()
				d[at] = bad
				assert unsafe { C.cx_hex_octets(&u8(back.data), &u8(d.data), usize(n)) } != 0, 'byte ${bad} at ${at} of ${n} octets read as a digit'
			}
		}
	}
}

// a long image decodes to the octets it spells, either case; a pair that is not two digits
// anywhere in it is no image
fn test_a_long_image_decodes_as_a_short_one() {
	for n in [4095, 4096, 4097, 70_001] {
		b := sup_octets(n)
		img := bytes_image(b)
		assert (bytes_image_octets(img) or { []u8{len: 1, init: 9} }) == b, 'octets of ${n}'
		assert (bytes_image_octets('0X' + img[2..].to_upper()) or { []u8{len: 1, init: 9} }) == b, 'upper-case image of ${n}'
		for at in [2, 3, n, 2 * n, 2 * n + 1] {
			for bad in [u8(`g`), `/`, `:`, `@`, ` `, 0, 0xff, `x`] {
				mut d := img.bytes()
				d[at] = bad
				if got := bytes_image_octets(d.bytestr()) {
					assert false, 'not an image: ${bad} at ${at} of ${n} answered ${got.len} octets'
				}
			}
		}
		// its text reads back as before
		t := 'ACGT\n'.repeat(n / 5 + 1)
		got := bytes_stdlib_builtin('bytes-to-string-utf8', [bytes_node(t.bytes())]) or { panic('no answer') }
		assert got.scalar_value().string_value() == t
	}
	bad := bytes_stdlib_builtin('bytes-to-string-utf8', [bytes_node([]u8{len: 5000, init: 0xff})]) or { panic('no answer') }
	assert bad.is_element() && bad.element_head().name == 'err'
	_ := cx.mk_null()
}
