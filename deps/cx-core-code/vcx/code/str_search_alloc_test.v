module code

// str_search_alloc_test.v — cx-home/cx-core-code#219: [$strings:rfind],
// find-all and count (rune_rfind, rune_find_all, rune_count) answer the
// code-point positions strings.md §3.2 names without decoding the string into
// a rune array, as find and find-from do since cx-core-code#217.

// ref_rfind / ref_find_all are the decoding searches the fix replaced, kept
// as the answer key (0-based code-point positions, -1 / [] when absent).
fn ref_rfind(s string, needle string) int {
	sr := s.runes()
	nr := needle.runes()
	if nr.len == 0 {
		return sr.len
	}
	for i := sr.len - nr.len; i >= 0; i-- {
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

fn ref_find_all(s string, needle string) []int {
	mut out := []int{}
	sr := s.runes()
	nr := needle.runes()
	if nr.len == 0 {
		return out
	}
	mut pos := 0
	for pos + nr.len <= sr.len {
		mut found := -1
		for i := pos; i + nr.len <= sr.len; i++ {
			mut ok := true
			for j in 0 .. nr.len {
				if sr[i + j] != nr[j] {
					ok = false
					break
				}
			}
			if ok {
				found = i
				break
			}
		}
		if found < 0 {
			break
		}
		out << found
		pos = found + nr.len
	}
	return out
}

fn test_rfind_find_all_count_answer_the_decoding_searches() {
	texts := ['', 'a', 'hello', 'abcabc', 'aaaa', 'aaa', 'héllo wörld héllo', 'naïve café — 東京 tōkyō 東京',
		'👋 hi 👋 there 👋', 'é', 'ééé']
	needles := ['', 'a', 'aa', 'l', 'lo', 'abc', 'é', 'éé', 'ö', 'héllo', '東京', 'ō', '👋', ' ', 'zz']
	for s in texts {
		for needle in needles {
			assert rune_rfind(s, needle) == ref_rfind(s, needle), 'rfind(${s}, ${needle})'
			all := ref_find_all(s, needle)
			assert rune_find_all(s, needle) == all, 'find-all(${s}, ${needle})'
			assert rune_count(s, needle) == all.len, 'count(${s}, ${needle})'
		}
	}
}

fn test_rfind_find_all_count_allocate_nothing_but_the_answer() {
	mut sb := []u8{cap: 2_000_016}
	for sb.len < 2_000_000 {
		sb << 'ACGTTGCA'.bytes()
	}
	ascii := sb.bytestr() + '>THREE'
	multi := 'é' + ascii
	assert rune_rfind(ascii, 'ACGT') == 1_999_992
	assert rune_rfind(multi, '>THREE') == 2_000_001
	assert rune_count(ascii, 'TTGC') == 250_000
	assert rune_find_all(multi, '>THREE') == [2_000_001]
	// bytes allocated since the last collection (a free does not lower it),
	// with no collection in between; the decoding searches allocated 8 MB a
	// call here, and count built a 250,000-position list to take its length
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut sum := 0
	for _ in 0 .. 10 {
		sum += rune_rfind(ascii, 'ACGT')
		sum += rune_rfind(multi, '>THREE')
		sum += rune_count(ascii, 'TTGC')
		sum += rune_count(multi, 'GCAA')
		sum += rune_find_all(multi, '>THREE')[0]
	}
	after := gc_heap_usage().bytes_since_gc
	assert sum == 10 * (1_999_992 + 2_000_001 + 250_000 + 249_999 + 2_000_001)
	assert gc_cycles() == c0, 'searches allocated enough to run a collection'
	assert after - before < 64 * 1024, 'searches allocated ${after - before} bytes'
}
