module code

// str_case_alloc_test.v — cx-home/cx-core-code#222: [$strings:upper], lower and
// case folding on text that is not pure ASCII write the answer's UTF-8 straight
// into one buffer. They decoded the input (s.runes()), built an output rune
// array with s.len runes of capacity (4x the input's bytes) and encoded it
// once more — about 9x the input a call.

// The ref_ functions are the three as they read before the fix (answer key).
fn ref_uc_upper(s string) string {
	if ascii7(s) {
		// an ASCII subject maps byte by byte (cx-private#1836: k-nucleotide
		// upper-cases 1.25M letters; the rune array was 5 bytes a letter); the
		// buffer, NUL-terminated, is the string (cx-core-code#218: bytestr()
		// copied the whole result again)
		mut o := []u8{len: s.len + 1}
		for i in 0 .. s.len {
			c := s[i]
			o[i] = if c >= `a` && c <= `z` { c - 32 } else { c }
		}
		return unsafe { tos(&u8(o.data), s.len) }
	}
	mut b := []rune{cap: s.len}
	for r in s.runes() {
		if !uc_write_full(mut b, uc_t().full_upper_keys, uc_t().full_upper_off,
			uc_t().full_upper_cps, r) {
			b << uc_upper_rune(r)
		}
	}
	return b.string()
}

fn ref_uc_lower(s string) string {
	if ascii7(s) {
		// as uc_upper: the NUL-terminated buffer is the string (cx-core-code#218)
		mut o := []u8{len: s.len + 1}
		for i in 0 .. s.len {
			c := s[i]
			o[i] = if c >= `A` && c <= `Z` { c + 32 } else { c }
		}
		return unsafe { tos(&u8(o.data), s.len) }
	}
	rs := s.runes()
	mut b := []rune{cap: rs.len}
	for i, r in rs {
		if r == 0x3a3 {
			b << if uc_final_sigma(rs, i) { rune(0x3c2) } else { rune(0x3c3) }
			continue
		}
		if !uc_write_full(mut b, uc_t().full_lower_keys, uc_t().full_lower_off,
			uc_t().full_lower_cps, r) {
			b << uc_lower_rune(r)
		}
	}
	return b.string()
}

fn ref_uc_case_fold(s string) string {
	mut b := []rune{cap: s.len}
	for r in s.runes() {
		if !uc_write_full(mut b, uc_t().fold_keys, uc_t().fold_off, uc_t().fold_cps, r) {
			b << r
		}
	}
	return b.string()
}

fn test_case_mapping_answers_as_before() {
	texts := ['', 'abc', 'ABC', 'héllo wörld', 'HÉLLO WÖRLD', 'straße', 'STRASSE', 'ﬁne ﬂow', 'İstanbul ıi',
		'ΟΔΟΣ ΟΔΟΣ.', 'Σ', 'ΑΣ', 'ΣΑ', 'σίσυφος', 'ǅungla ǆ', '東京 tōkyō', 'Ωmega ω', '🙂 face', 'ŉ',
		'ﬀ ﬃ', 'ΐ', 'ǰ', 'ẞ', 'Ꭰ', 'ꭰ', 'ȧ', 'ΆΈΉ', 'mixed ÀÉÎõü 123']
	for s in texts {
		assert uc_upper(s) == ref_uc_upper(s), 'upper(${s})'
		assert uc_lower(s) == ref_uc_lower(s), 'lower(${s})'
		assert uc_case_fold(s) == ref_uc_case_fold(s), 'case-fold(${s})'
	}
}

// case_allocated answers what `f` allocates, read as bytes allocated since
// the last collection (a free does not lower it), with no collection between.
fn case_allocated(name string, f fn () int) (u64, int) {
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := f()
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'a collection ran while measuring ${name}'
	return u64(after - before), n
}

fn test_case_mapping_allocates_about_its_answer() {
	lower_text := 'naïve café — tōkyō über déjà vu '.repeat(30_000)
	upper_text := ref_uc_upper(lower_text)
	for name, f in {
		'upper':     fn [lower_text] () int {
			return uc_upper(lower_text).len
		}
		'lower':     fn [upper_text] () int {
			return uc_lower(upper_text).len
		}
		'case-fold': fn [upper_text] () int {
			return uc_case_fold(upper_text).len
		}
	} {
		bytes, n := case_allocated(name, f)
		assert n >= lower_text.len - 30_000, '${name}: a ${n}-byte answer'
		// the answer once and its growth slack; the decoded input and the
		// output rune array were about 9x
		assert bytes < u64(n) * 2, '${name} allocated ${bytes} bytes for a ${n}-byte answer'
	}
}
