module code

// fused_find_rare_test.v — cx-core-code#309 (cx pivots TPC-H q13, cx build --native): sf_find
// locates a literal by its rarest byte (sf_find_pivot: a fixed rank of English letters, the space
// the most common, any byte not ranked the rarest; the first of equal ranks), not its first —
// q13's "special" by its 'p', "requests" by its 'q'. Its first byte 's' is among the commonest in
// TPC-H's comments: memchr stopped at most of a comment's words, each a compare of the rest (at
// SF1 on box-p, cell box-p-cea29, core 4e21246b, cx build --native, W/sym29: memchr 40 of q13's
// selection workers' 66 ms). The answers are string.index's — the first occurrence — for texts and
// literals of every shape the first-byte search was tested on, the pivot anywhere in the literal,
// and with CX_FUSED_FIND_RARE=0 (g_sf_find_rare_off) the first byte as before.

fn ffr_text(x0 u64, n int, alpha string) (string, u64) {
	mut x := x0
	mut b := []u8{len: n}
	for i in 0 .. n {
		x = x * 6364136223846793005 + 1442695040888963407
		b[i] = alpha[int((x >> 33) % u64(alpha.len))]
	}
	return b.bytestr(), x
}

fn test_sf_find_pivots_on_the_literal_s_rarest_byte() {
	defer {
		g_sf_find_rare_off = false
	}
	assert sf_find_pivot('special') == 1, 'special: ${sf_find_pivot('special')}'
	assert sf_find_pivot('requests') == 2, 'requests: ${sf_find_pivot('requests')}'
	assert sf_find_pivot('green') == 0, 'green: ${sf_find_pivot('green')}'
	assert sf_find_pivot('e') == 0
	assert sf_find_pivot('ee') == 0
	assert sf_find_pivot('the#3') == 3, 'the#3: ${sf_find_pivot('the#3')}'
	g_sf_find_rare_off = true
	assert sf_find_pivot('requests') == 0, 'requests off: ${sf_find_pivot('requests')}'
}

fn test_sf_find_by_its_pivot_answers_the_first_occurrence() {
	defer {
		g_sf_find_rare_off = false
	}
	mut x := u64(309061)
	mut found := 0
	mut missed := 0
	// alphabets of a common and a rare byte (the pivot inside, at the end, at the start), the
	// words of q13's comments, overlaps (a literal that repeats its own start)
	for alpha in ['e', 'eq', 'eqz', 'te ', 'spcialrqu ', 'abcdefghijklmnopqrstuvwxyz '] {
		for round in 0 .. 4000 {
			s, x1 := ffr_text(x, round % 73, alpha)
			p, x2 := ffr_text(x1, 1 + round % 9, alpha)
			x = x2
			want := s.index_(p)
			for off in [false, true] {
				g_sf_find_rare_off = off
				got := sf_find(s.str, s.len, p)
				assert got == want, 'find `${p}` in `${s}` (off ${off}): ${got}, string.index answers ${want}'
			}
			g_sf_find_rare_off = false
			if want >= 0 {
				found++
			} else {
				missed++
			}
		}
	}
	assert found > 1000 && missed > 1000, 'the cases are one-sided: ${found} found, ${missed} not'
	// q13's words, the pivot's byte before the literal's place, a hit at either end
	cases := {
		'special requests':                       ['requests', 'special', 'quests', 'q']
		'pending special packages requests':      ['special', 'requests', 'packages', 'sp']
		'qqqrequests':                            ['requests', 'qrequests', 'qqq', 'qq']
		'spspspecial':                            ['special', 'spspe', 'pec', 'l']
		'carefully final deposits detect slyly':  ['special', 'slyly', 'carefully', 'ly', ' ']
	}
	for s, ps in cases {
		for p in ps {
			assert sf_find(s.str, s.len, p) == s.index_(p), 'find `${p}` in `${s}`'
		}
	}
	assert sf_find(''.str, 0, 'q') == -1
	assert sf_find('abc'.str, 3, '') == -1
	assert sf_find('q'.str, 1, 'qq') == -1
}
