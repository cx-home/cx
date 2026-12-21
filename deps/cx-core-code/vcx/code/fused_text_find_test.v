module code

// fused_text_find_test.v — cx-core-code#309 (cx pivots TPC-H q13, cx build --native): a selection's
// text tests ([$contains F "lit"], and q13's / q16's "A, then B after it") find their literal with
// sf_find — the literal's first byte located by memchr, the rest compared in place — and read the
// text after A where it lies. They called string.index, whose search prepares a prefix table for
// every text and steps a byte at a time (builtin string_index_kmp: 131 of the scan workers' 255
// samples in q13 at SF1 on box-p, cell box-p-cea23, 1 ms samples), and sf_text_then copied the text
// after A to search it (string_substr under the heap's lock). The answers are string.index's: the
// first occurrence, for texts and literals of every shape below; with the switch off, the old path.

fn ftf_text(x0 u64, n int, alpha int) (string, u64) {
	mut x := x0
	mut b := []u8{len: n}
	for i in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		b[i] = u8(`a` + int((x >> 33) % u64(alpha)))
	}
	return b.bytestr(), x
}

fn test_sf_find_answers_the_first_occurrence_as_string_index_does() {
	mut x := u64(309042)
	mut found := 0
	mut missed := 0
	// short alphabets: repeated prefixes and overlaps (aab in aaab), a hit at the start, the end
	for alpha in [1, 2, 3, 26] {
		for round in 0 .. 4000 {
			s, x1 := ftf_text(x, round % 61, alpha)
			p, x2 := ftf_text(x1, 1 + round % 7, alpha)
			x = x2
			want := s.index_(p)
			got := sf_find(s.str, s.len, p)
			assert got == want, 'find `${p}` in `${s}`: ${got}, string.index answers ${want}'
			if want >= 0 {
				found++
			} else {
				missed++
			}
		}
	}
	assert found > 1000 && missed > 1000, 'the cases are one-sided: ${found} found, ${missed} not'
	// the edges
	assert sf_find(''.str, 0, 'a') == -1
	assert sf_find('abc'.str, 3, '') == -1
	assert sf_find('abc'.str, 3, 'abcd') == -1
	assert sf_find('abc'.str, 3, 'abc') == 0
	assert sf_find('abc'.str, 3, 'c') == 2
	assert sf_find('aaab'.str, 4, 'aab') == 1
	assert sf_find('special requests'.str, 16, 'requests') == 8
}

fn test_the_text_tests_answer_as_the_walkers_string_calls() {
	mut x := u64(309043)
	for alpha in [2, 3] {
		for round in 0 .. 6000 {
			s, x1 := ftf_text(x, round % 47, alpha)
			a, x2 := ftf_text(x1, 1 + round % 4, alpha)
			b0, x3 := ftf_text(x2, 1 + round % 3, alpha)
			x = x3
			b := if round % 11 == 0 { '' } else { b0 }
			// q13 / q16: A occurs, and B occurs after A's first occurrence
			mut want := false
			if i := s.index(a) {
				want = s[i + a.len..].contains(b)
			}
			for off in [false, true] {
				g_sf_find_off = off
				got := sf_text_then(s, a, b)
				tc := sf_text_test(0, s, b)
				g_sf_find_off = false
				assert got == want, '`${a}` then `${b}` in `${s}` (off ${off}): ${got}, the walker answers ${want}'
				assert tc == s.contains(b), '[\$contains `${s}` `${b}`] (off ${off}): ${tc}'
			}
			assert sf_text_test(1, s, a) == s.starts_with(a)
			assert sf_text_test(2, s, a) == s.ends_with(a)
		}
	}
}
