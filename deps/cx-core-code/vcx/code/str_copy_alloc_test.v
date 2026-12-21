module code

// str_copy_alloc_test.v — cx-home/cx-core-code#218: [$strings:replace],
// [$strings:upper] and [$strings:lower] allocate their result once. Each built
// the result and then copied all of it again (strings.Builder.str() memdups,
// []u8.bytestr() mallocs and copies), so a call peaked at twice its result:
// 480 MB over k-nucleotide's 254 MB input (cx-core-code#177).

fn test_replace_upper_lower_answer_as_before() {
	texts := ['', 'a', 'abc', 'a\nb\nc\n', '\n\n', 'aXbXXc', 'MiXeD case 123 !?', 'héllo wörld',
		'ﬁ straße', 'aaaa']
	for s in texts {
		for pair in [['\n', ''], ['X', 'yy'], ['a', ''], ['aa', 'b'], ['', 'z'], ['ö', 'o'],
			['zz', 'q']] {
			assert str_replace_n(s, pair[0], pair[1], -1) == if pair[0] == '' {
				s
			} else {
				s.replace(pair[0], pair[1])
			}, 'replace(${s}, ${pair})'
		}
		assert str_replace_n('aXbXXc', 'X', '-', 2) == 'a-b-Xc'
		assert str_replace_n('aXbXXc', 'X', '-', 0) == 'aXbXXc'
		if ascii7(s) {
			assert uc_upper(s) == s.to_upper(), 'upper(${s})'
			assert uc_lower(s) == s.to_lower(), 'lower(${s})'
		}
	}
	assert uc_upper('héllo wörld') == 'HÉLLO WÖRLD'
	assert uc_upper('straße') == 'STRASSE'
	assert uc_lower('HÉLLO') == 'héllo'
}

// allocated answers what `f` allocates, read as bytes allocated since the
// last collection (a free does not lower it), with no collection in between.
fn allocated(f fn () int) (u64, int) {
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := f()
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'a collection ran while measuring'
	return u64(after - before), n
}

fn test_replace_upper_lower_allocate_their_result_once() {
	mut sb := []u8{cap: 4_200_000}
	for sb.len < 4_000_000 {
		sb << 'acgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgtacgt\n'.bytes()
	}
	s := sb.bytestr()
	up := s.to_upper()
	for name, f in {
		'replace': fn [s] () int {
			return str_replace_n(s, '\n', '', -1).len
		}
		'upper':   fn [s] () int {
			return uc_upper(s).len
		}
		'lower':   fn [up] () int {
			return uc_lower(up).len
		}
	} {
		bytes, n := allocated(f)
		assert n > 3_900_000, '${name}: ${n} bytes answered'
		// one copy of the result and slack; the double copy was 2x
		assert bytes < u64(n) * 5 / 4, '${name} allocated ${bytes} bytes for a ${n}-byte result'
	}
}

// replace_ref is the replace the fast scan must answer as: every
// non-overlapping occurrence of `from`, left to right, up to `limit`
// (limit < 0: all), a byte compare at every offset.
fn replace_ref(s string, from string, to string, limit int) string {
	if from.len == 0 || limit == 0 {
		return s
	}
	mut out := []u8{}
	mut i := 0
	mut done := 0
	for i < s.len {
		if (limit < 0 || done < limit) && i + from.len <= s.len && s[i..i + from.len] == from {
			out << to.bytes()
			i += from.len
			done++
		} else {
			out << s[i]
			i++
		}
	}
	return out.bytestr()
}

// cx-examples#249 (reverse-complement's newline strip, strings.md §3.5):
// replace finds each match by its first byte with memchr and copies the runs
// between whole; it answers as the byte compare at every offset over every
// match shape — a match at either end, matches side by side, a first byte
// that repeats inside `from`, a partial match at the end, a limit, and an
// answer shorter, as long as and longer than the subject.
fn test_replace_answers_as_a_compare_at_every_offset() {
	alpha := 'ab\nX'
	mut seed := u32(2491)
	for n in 0 .. 400 {
		mut sb := []u8{}
		for _ in 0 .. n % 97 {
			seed = seed * 1103515245 + 12345
			sb << alpha[int((seed >> 16) % u32(alpha.len))]
		}
		s := sb.bytestr()
		for from in ['\n', 'a', 'ab', 'aab', 'ba', '\n\n', 'X\n', 'aaaa'] {
			for to in ['', 'z', 'zz', 'zzz', 'zzzzz'] {
				for limit in [-1, 0, 1, 2, 5] {
					want := replace_ref(s, from, to, limit)
					assert str_replace_n(s, from, to, limit) == want, 'replace(${s}, ${from}, ${to}, ${limit})'
					assert str_replace_n_room(s, from, to, limit, 4096) == want, 'replace room(${s}, ${from}, ${to}, ${limit})'
				}
			}
		}
	}
}

// utf8_validate_ref is the byte walk utf8_validate must answer as (the
// validation before the eight-byte ASCII step, cx-examples#249).
fn utf8_validate_ref(b []u8) bool {
	mut i := 0
	for i < b.len {
		c0 := b[i]
		if c0 < 0x80 {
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
			return false
		}
		if i + size > b.len {
			return false
		}
		for k in 1 .. size {
			cc := b[i + k]
			if cc & 0xC0 != 0x80 {
				return false
			}
			cp = (cp << 6) | u32(cc & 0x3F)
		}
		if cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF) {
			return false
		}
		i += size
	}
	return true
}

// cx-examples#249: a text read whole is validated eight ASCII bytes at a
// step; it answers as the byte walk over ASCII runs of every length and
// alignment around well-formed, truncated, overlong, surrogate and stray
// continuation sequences.
fn test_utf8_validate_answers_as_the_byte_walk() {
	pieces := [[u8(`a`)], 'é'.bytes(), '€'.bytes(), '𝄞'.bytes(), [u8(0x80)], [u8(0xC0), 0xAF],
		[u8(0xED), 0xA0, 0x80], [u8(0xE2), 0x82], [u8(0xF4), 0x90, 0x80, 0x80], [u8(0xFF)]]
	mut seed := u32(249)
	for n in 0 .. 3000 {
		mut b := []u8{}
		for _ in 0 .. 1 + n % 5 {
			seed = seed * 1103515245 + 12345
			for _ in 0 .. int((seed >> 16) % 23) {
				b << u8(`A` + (n % 26))
			}
			seed = seed * 1103515245 + 12345
			if (seed >> 16) % 3 != 0 {
				b << pieces[int((seed >> 16) % u32(pieces.len))]
			}
		}
		for off in 0 .. 9 {
			if off <= b.len {
				assert utf8_validate(b[off..]) == utf8_validate_ref(b[off..]), 'utf8_validate(${b[off..]})'
			}
		}
	}
	mut big := []u8{len: 1 << 20, init: `C`}
	assert utf8_validate(big)
	big[big.len - 1] = 0x80
	assert !utf8_validate(big)
	big[big.len - 1] = `C`
	big[(1 << 19) + 3] = 0xC3
	assert !utf8_validate(big)
}

fn str_ascii_no_cr_ref(s string) bool {
	for c in s.bytes() {
		if c >= 0x80 || c == `\r` {
			return false
		}
	}
	return true
}

// str_ascii_no_cr answers as the byte walk (strings.md §3.6: the texts whose
// grapheme clusters are their bytes) over ASCII runs of every length and
// alignment around a CR, a byte of 0x80 or more, and bytes beside CR (0x0C,
// 0x0E, 0x8D) that a word-at-a-time test could mistake for one.
fn test_str_ascii_no_cr_answers_as_the_byte_walk() {
	pieces := [[u8(`a`)], [u8(`\r`)], [u8(`\n`)], [u8(0x0C)], [u8(0x0E)], [u8(0x8D)], [u8(0x80)],
		[u8(0x7F)], [u8(0x00)], 'é'.bytes(), [u8(`\r`), `\n`]]
	mut seed := u32(249)
	for n in 0 .. 3000 {
		mut b := []u8{}
		for _ in 0 .. 1 + n % 5 {
			seed = seed * 1103515245 + 12345
			for _ in 0 .. int((seed >> 16) % 23) {
				b << u8(`A` + (n % 26))
			}
			seed = seed * 1103515245 + 12345
			if (seed >> 16) % 3 != 0 {
				b << pieces[int((seed >> 16) % u32(pieces.len))]
			}
		}
		for off in 0 .. 9 {
			if off <= b.len {
				s := b[off..].bytestr()
				assert str_ascii_no_cr(s) == str_ascii_no_cr_ref(s), 'str_ascii_no_cr(${b[off..]})'
			}
		}
	}
	mut big := []u8{len: 1 << 20, init: `C`}
	assert str_ascii_no_cr(big.bytestr())
	big[big.len - 1] = `\r`
	assert !str_ascii_no_cr(big.bytestr())
	big[big.len - 1] = `C`
	big[(1 << 19) + 3] = 0x8D
	assert !str_ascii_no_cr(big.bytestr())
}
