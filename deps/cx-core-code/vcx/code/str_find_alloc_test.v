module code

// str_find_alloc_test.v — cx-home/cx-core-code#217: [$strings:find] and
// find-from (rune_find_from) answer the code-point position strings.md §3.2
// names without decoding the string into a rune array. They decoded every
// call — 4 bytes a character, about 1 GB to find '>THREE' in k-nucleotide's
// 254 MB official-size input (cx-core-code#177).

// ref_find_from is the decoding finder the fix replaced, kept as the answer
// key: the 0-based code-point position of needle in s at or after code
// point `from`, or -1.
fn ref_find_from(s string, needle string, from int) int {
	sr := s.runes()
	nr := needle.runes()
	if nr.len == 0 {
		if from <= sr.len {
			return if from < 0 { 0 } else { from }
		}
		return -1
	}
	start := if from < 0 { 0 } else { from }
	for i := start; i + nr.len <= sr.len; i++ {
		mut ok := true
		for j in 0 .. nr.len {
			if sr[i + j] != nr[j] {
				ok = false
				break
			}
		}
		if ok {
			return i
		}
	}
	return -1
}

fn test_find_from_answers_the_decoding_finders_positions() {
	texts := ['', 'a', 'hello', 'abcabc', 'héllo wörld', 'naïve café — 東京 tōkyō',
		'👋 hi 👋 there', 'aaaa', 'é']
	needles := ['', 'a', 'l', 'lo', 'abc', 'é', 'ö', 'wörld', '東京', 'ō', '👋', ' ', 'zz',
		'aa', 'café — ']
	for s in texts {
		n := s.runes().len
		for needle in needles {
			for from in [-3, -1, 0, 1, 2, 3, n - 1, n, n + 1, n + 5] {
				got := rune_find_from(s, needle, from)
				want := ref_find_from(s, needle, from)
				assert got == want, 'find-from(${s}, ${needle}, ${from}): ${got}, want ${want}'
			}
		}
	}
}

fn test_find_allocates_nothing() {
	// 2 MB of ASCII with the needle at the end, and a multi-byte copy of it
	mut sb := []u8{cap: 2_000_016}
	for sb.len < 2_000_000 {
		sb << 'ACGTTGCA'.bytes()
	}
	ascii := sb.bytestr() + '>THREE'
	multi := 'é' + ascii
	assert rune_find_from(ascii, '>THREE', 0) == 2_000_000
	assert rune_find_from(multi, '>THREE', 0) == 2_000_001
	assert rune_find_from(multi, '>THREE', 1_000_000) == 2_000_001
	assert rune_find_from(ascii, 'TTTT', 0) == -1
	// what the loop allocates, read as bytes allocated since the last
	// collection (a free does not lower it) with no collection in between;
	// the decoding finder allocated 8 MB a call here
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut sum := 0
	for _ in 0 .. 25 {
		sum += rune_find_from(ascii, '>THREE', 0)
		sum += rune_find_from(multi, '>THREE', 7)
	}
	after := gc_heap_usage().bytes_since_gc
	assert sum == 25 * (2_000_000 + 2_000_001)
	assert gc_cycles() == c0, 'finds allocated enough to run a collection'
	assert after - before < 64 * 1024, 'finds allocated ${after - before} bytes'
}
