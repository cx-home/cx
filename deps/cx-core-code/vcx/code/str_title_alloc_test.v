module code

// str_title_alloc_test.v — cx-home/cx-core-code#226: [$strings:title] reads
// its neighbours at byte offsets and writes the answer's UTF-8 into one
// buffer. It decoded the string into a rune array, built a second of s.len
// runes, and lowercased every non-initial character through a fresh string
// and a fresh rune array.

// ref_title_case is title_case as it read before the fix (the answer key).
fn ref_title_case(s string) string {
	mut b := []rune{cap: s.len}
	mut at_boundary := true
	rs := s.runes()
	for i, r in rs {
		// UAX #29 WB6/WB7 (REFUTE-1 on the union): an apostrophe between two
		// letters is MidLetter — no word boundary, so "it's" stays one word.
		if (r == `'` || r == `\u2019`) && i > 0 && i + 1 < rs.len && is_unicode_alpha(rs[i - 1])
			&& is_unicode_alpha(rs[i + 1]) {
			b << r
			continue
		}
		// a combining mark continues its word (UAX #29 WB4)
		if !at_boundary && uc_is_mark(r) {
			b << r
			continue
		}
		// a word character: a letter, a digit, or any cased character (the
		// Other_Lowercase / Other_Uppercase ones: U+0345, Ⅰ, Ⓐ)
		if is_unicode_alpha(r) || is_unicode_digit(r) || uc_is_cased(r) {
			if at_boundary {
				// the full titlecase mapping (ß → Ss, ﬁ → Fi; cx-private#1871 §5)
				uc_title_into(mut b, r)
			} else if r == 0x3a3 {
				b << if uc_final_sigma(rs, i) { rune(0x3c2) } else { rune(0x3c3) }
			} else {
				b << uc_lower(r.str()).runes()
			}
			at_boundary = false
		} else {
			b << r
			at_boundary = true
		}
	}
	return b.string()
}

fn test_title_answers_as_before() {
	texts := ['', 'a', 'hello world', 'HELLO WORLD', "it's a dog's life", 'l’été arrive', 'o\'neil o\'',
		"'quoted' words", 'ﬁne ﬂow', 'straße weiß', 'ǆemal ǅ ǲ', 'é́cole', 'áb', '123abc 4th',
		'ΟΔΟΣ ΟΔΟΣ', 'σίσυφος', 'hello-world_foo.bar', 'ⅰⅱ ⓐⓑ', '東京 tōkyō', '🙂smile', 'İSTANBUL', 'xͅy']
	for s in texts {
		assert title_case(s) == ref_title_case(s), 'title(${s})'
	}
}

fn test_title_allocates_about_its_answer() {
	text := "naïve café — tōkyō's über déjà vu ".repeat(30_000)
	want := ref_title_case(text).len
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := title_case(text).len
	after := gc_heap_usage().bytes_since_gc
	assert n == want
	// the answer once and its growth slack; a per-character string and rune
	// array made it tens of times the text
	assert gc_cycles() == c0, 'title ran a collection'
	assert u64(after - before) < u64(n) * 2, 'title allocated ${after - before} bytes for a ${n}-byte answer'
}
