module code

import cx

// str_wide_kernels_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64: ~300 ms of user time against Go's
// 130). Of those, translate took 65 ms (a pass that asks whether the subject is ASCII, then a
// table lookup a byte through a pointer) and reverse 29 ms (a word a step). The kernels of
// cx_str_kernels.c do each sixteen bytes a step, and translate's reads the subject once: it
// answers the OR of the bytes it read, so a byte past ASCII is seen in the same pass.

fn swk_text(n int, seed int) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(((i + seed) * 37 + (i + seed) / 128 * 11) & 0x7f)
	}
	return b
}

fn swk_table() []u8 {
	mut t := []u8{len: 128, init: u8(index)}
	fr := 'ACGTUMRWSYKVHDBNacgtumrwsykvhdbn'
	to := 'TGCAAKYWSRMBDHVNTGCAAKYWSRMBDHVN'
	for i in 0 .. fr.len {
		t[fr[i]] = to[i]
	}
	// the corners of both halves of the table
	t[0] = `z`
	t[63] = `!`
	t[64] = 0x7f
	t[127] = 1
	return t
}

// each byte of an ASCII text is its table entry, at every length around a step and every
// alignment of the text and of the answer
fn test_the_translate_kernel_answers_the_table_a_byte() {
	t := swk_table()
	for n in [0, 1, 2, 7, 8, 15, 16, 17, 31, 32, 33, 47, 48, 63, 64, 65, 100, 127, 128, 129, 255,
		4099, 70_001] {
		for off in [0, 1, 3] {
			src := swk_text(n + off, n)[off..]
			mut want := []u8{len: n}
			for i in 0 .. n {
				want[i] = t[src[i]]
			}
			mut dst := []u8{len: n + off + 1}
			acc := unsafe {
				C.cx_str_translate7(&u8(dst.data) + off, &u8(src.data), usize(n), &u8(t.data))
			}
			assert acc & 0x80 == 0, 'ascii ${n} at ${off}'
			assert dst[off..off + n] == want, 'translate of ${n} bytes at ${off}'
			assert dst[off + n] == 0, 'a byte past the answer of ${n} written'
		}
	}
}

// a byte past ASCII anywhere in the text is told: the kernel's answer has its high bit
fn test_the_translate_kernel_tells_a_byte_past_ascii() {
	t := swk_table()
	for n in [1, 15, 16, 17, 33, 64, 100] {
		for at in 0 .. n {
			mut src := swk_text(n, 5)
			src[at] = u8(0x80 + (at * 3) % 128)
			mut dst := []u8{len: n + 1}
			acc := unsafe { C.cx_str_translate7(&u8(dst.data), &u8(src.data), usize(n), &u8(t.data)) }
			assert acc & 0x80 != 0, 'the byte at ${at} of ${n} not told'
		}
	}
}

// the reverse kernel answers the bytes last to first
fn test_the_reverse_kernel_answers_the_bytes_last_first() {
	for n in [0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 33, 47, 48, 49, 100, 255, 256, 257, 4099, 70_001] {
		for off in [0, 1, 5] {
			src := swk_text(n + off, n + 3)[off..]
			mut want := []u8{len: n}
			for i in 0 .. n {
				want[i] = src[n - 1 - i]
			}
			mut dst := []u8{len: n + off + 1}
			unsafe { C.cx_str_reverse(&u8(dst.data) + off, &u8(src.data), usize(n)) }
			assert dst[off..off + n] == want, 'reverse of ${n} bytes at ${off}'
			assert dst[off + n] == 0, 'a byte past the answer of ${n} written'
		}
	}
}

fn swk_str(s string) cx.Node {
	return cx.mk_scalar(.string_type, cx.sv_string(s))
}

// the verb takes the kernel for an ASCII table and reads the subject once; a subject with a
// character past ASCII gets the same answer as before, a code point at a time
fn test_translate_takes_the_kernel_and_keeps_its_answers() {
	fr := swk_str('ACGTacgt')
	to := swk_str('TGCATGCA')
	long := 'GATTACA-gattaca\n'.repeat(5000)
	before := g_str_translate_kernel
	got := str_translate(long, fr, [to])
	assert g_str_translate_kernel == before + 1, 'an ASCII subject did not take the kernel'
	assert got.scalar_value().string_value() == 'CTAATGT-CTAATGT\n'.repeat(5000)
	assert str_translate('', fr, [to]).scalar_value().string_value() == ''
	// a character past ASCII in the subject: the kernel tells it, the answer is the walk's
	mixed := 'GATTACA é gattaca — ' + 'acgt'.repeat(40) + 'ü'
	got2 := str_translate(mixed, fr, [to])
	assert got2.scalar_value().string_value() == 'CTAATGT é CTAATGT — ' + 'TGCA'.repeat(40) + 'ü'
	// a table entry past ASCII is no byte table
	before3 := g_str_translate_kernel
	got3 := str_translate('abcabc', swk_str('ab'), [swk_str('éb')])
	assert g_str_translate_kernel == before3
	assert got3.scalar_value().string_value() == 'ébcébc'
}

// the reverse verb's bytes come last to first at every short length
fn test_reverse_keeps_its_answers() {
	assert str_reverse_bytes('') == ''
	assert str_reverse_bytes('a') == 'a'
	assert str_reverse_bytes('0123456789abcdefghijklmnopqrstuvwxyz') == 'zyxwvutsrqponmlkjihgfedcba9876543210'
}

// the checking reverse answers the bytes last to first and tells, in the same pass, a byte past
// ASCII or a CR anywhere in the text (a text whose clusters are not its bytes)
fn test_the_checking_reverse_tells_a_cr_and_a_byte_past_ascii() {
	for n in [0, 1, 2, 7, 8, 9, 15, 16, 17, 31, 32, 33, 47, 48, 49, 100, 255, 4099] {
		mut src := swk_text(n, n + 3)
		for i in 0 .. n {
			if src[i] == `\r` {
				src[i] = `r`
			}
		}
		mut want := []u8{len: n}
		for i in 0 .. n {
			want[i] = src[n - 1 - i]
		}
		mut dst := []u8{len: n + 1}
		flag := unsafe { C.cx_str_reverse7(&u8(dst.data), &u8(src.data), usize(n)) }
		assert flag == 0, 'plain ASCII of ${n} bytes flagged ${flag}'
		assert dst[..n] == want, 'reverse of ${n} bytes'
		assert dst[n] == 0
		if n > 130 {
			continue
		}
		for at in 0 .. n {
			for bad in [u8(`\r`), 0x80, 0xc3, 0xff] {
				mut t := src.clone()
				t[at] = bad
				f := unsafe { C.cx_str_reverse7(&u8(dst.data), &u8(t.data), usize(n)) }
				assert f != 0, 'byte ${bad} at ${at} of ${n} not told'
			}
		}
	}
}

// the verb reverses an ASCII text in the one pass and keeps its clusters where the text has any
fn test_reverse_takes_the_checking_kernel_and_keeps_its_clusters() {
	long := 'GATTACA-gattaca\n'.repeat(5000)
	before := g_str_reverse_kernel
	got := strings_stdlib_builtin('str-reverse', [swk_str(long)]) or { panic('no answer') }
	assert g_str_reverse_kernel == before + 1, 'an ASCII text did not take the checking kernel'
	assert got.scalar_value().string_value() == '\nacattag-ACATTAG'.repeat(5000)
	for pair in [['', ''], ['a', 'a'], ['abc', 'cba'], ['ab\r\ncd', 'dc\r\nba'], ['Würst', 'tsrüW'],
		['héllo', 'olléh'], ['a\rb', 'b\ra']] {
		r := strings_stdlib_builtin('str-reverse', [swk_str(pair[0])]) or { panic('no answer') }
		assert r.scalar_value().string_value() == pair[1], 'reverse of ${pair[0].bytes()}'
	}
	crlf := 'line one\r\nline two\r\n'.repeat(300)
	r2 := strings_stdlib_builtin('str-reverse', [swk_str(crlf)]) or { panic('no answer') }
	assert r2.scalar_value().string_value() == '\r\nowt enil\r\neno enil'.repeat(300)
}

// the reverse and the translate of a text in its own place, one pass
// (cx_str_revtr7, https://github.com/cx-home/cx-private/issues/2052)
fn test_the_in_place_kernel_answers_the_reverse_translated() {
	t := swk_table()
	for n in [0, 1, 2, 3, 7, 8, 15, 16, 17, 31, 32, 33, 47, 48, 49, 63, 64, 65, 100, 255, 256, 257,
		4099, 70_001] {
		for off in [0, 1, 5] {
			mut buf := swk_text(n + off + 1, n + 7)
			for i in 0 .. buf.len {
				if buf[i] == 13 {
					buf[i] = 65
				}
			}
			guard := buf[off + n]
			mut want := []u8{len: n}
			for i in 0 .. n {
				want[i] = t[buf[off + n - 1 - i]]
			}
			rc := unsafe { C.cx_str_revtr7(&u8(buf.data) + off, usize(n), &u8(t.data)) }
			assert rc == 0, 'ascii without a cr, ${n} at ${off}'
			assert buf[off..off + n] == want, 'reverse translated of ${n} bytes at ${off}'
			assert buf[off + n] == guard, 'a byte past the text of ${n} written'
		}
	}
}

fn test_the_in_place_kernel_tells_a_cr_and_a_byte_past_ascii() {
	t := swk_table()
	for n in [1, 2, 15, 16, 17, 31, 32, 33, 64, 100] {
		for at in 0 .. n {
			for bad in [u8(13), u8(0x80 + (at * 3) % 128)] {
				mut buf := swk_text(n, 5)
				for i in 0 .. buf.len {
					if buf[i] == 13 {
						buf[i] = 65
					}
				}
				buf[at] = bad
				rc := unsafe { C.cx_str_revtr7(&u8(buf.data), usize(n), &u8(t.data)) }
				assert rc != 0, 'the byte ${bad} at ${at} of ${n} not told'
			}
		}
	}
}

// str_fstr_revtr answers what the three verbs answer in order, or none; the
// subject is never written
fn test_the_fused_text_is_the_three_verbs_answer() {
	mut env := MatchEnv{}
	from := 'ACGTacgt'
	to := 'TGCATGCA'
	for s in ['ACGTACgtNNacgtTTGAC\nGGn\n', 'ACGTTTGGACCAnnACGTA', '\n', '\n\n\nA', 'A\n'.repeat(1000),
		'ACGTNacgtn'.repeat(7001), ('ACGTTGCAAC'.repeat(6) + '\n').repeat(300)] {
		keep := s.clone()
		g0 := g_str_fstr_fused
		got := str_fstr_revtr(s, '\n', '', from, to) or { '<none>' }
		v1 := dispatch_call_fallback('str-replace', [swk_str(s), swk_str('\n'), swk_str('')], mut
			env) or { panic('replace') }
		v2 := dispatch_call_fallback('str-reverse', [v1], mut env) or { panic('reverse') }
		v3 := dispatch_call_fallback('str-translate', [v2, swk_str(from), swk_str(to)], mut
			env) or { panic('translate') }
		want := v3.scalar_value().string_value()
		if want.len == 0 {
			assert got == '<none>', 'an empty answer is the verbs\''
		} else {
			assert got == want, 'the fused text of ${s.len} bytes'
			assert g_str_fstr_fused == g0 + 1
		}
		assert s == keep, 'the subject of ${s.len} bytes was written'
	}
	for s in ['AC\r\nGT\n', 'ACé\nGT', 'é', 'A\rC'] {
		keep := s.clone()
		if _ := str_fstr_revtr(s, '\n', '', from, to) {
			assert false, 'a text with a CR or past ASCII is the verbs\' own'
		}
		assert s == keep
	}
}
