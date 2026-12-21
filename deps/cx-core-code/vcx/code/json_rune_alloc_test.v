module code

// json_rune_alloc_test.v — cx-home/cx-core-code#225 (whole-string decodes,
// the #217 class): json_decode_rune_at decodes the code point at byte i in
// place. It copied s[i..i+n] and decoded that into a rune array to read one
// code point — two allocations per non-ASCII character a JSON text carries.

// ref_json_decode_rune_at is the decoder as it read before the fix.
fn ref_json_decode_rune_at(s string, i int) (rune, int) {
	b := s[i]
	n := if b >= 0xF0 {
		4
	} else if b >= 0xE0 {
		3
	} else if b >= 0xC0 {
		2
	} else {
		1
	}
	if i + n > s.len {
		return rune(b), 1
	}
	return s[i..i + n].runes()[0], n
}

fn test_json_decode_rune_at_answers_as_before() {
	texts := ['a', 'é', '東', '🙂', 'aé東🙂z', '\xc3', '\xe6\x9d', '\xf0\x9f\x99', '\xc3(', '\xe6(x',
		'\xff\xfe', '\x80abc', 'x\xc0\xaf', '\xf8\x88\x80\x80\x80']
	for s in texts {
		for i in 0 .. s.len {
			r, n := json_decode_rune_at(s, i)
			wr, wn := ref_json_decode_rune_at(s, i)
			assert r == wr && n == wn, 'decode(${s.bytes()}, ${i}): ${r} ${n}, want ${wr} ${wn}'
		}
	}
}

fn test_json_decode_rune_at_allocates_nothing() {
	text := 'naïve café — 東京 🙂 '.repeat(5_000)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	mut i := 0
	for i < text.len {
		_, k := json_decode_rune_at(text, i)
		i += k
		n++
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == text.runes().len
	assert gc_cycles() == c0, 'decoding ran a collection'
	assert after - before < 64 * 1024, 'decoding allocated ${after - before} bytes'
}
