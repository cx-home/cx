module code

// str_strip_revtr_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64; native-fable-p/p2/st4-sample.txt):
// the one host site of a translate over a reverse over [$str:replace TEXT "\n" ''] made the
// replace's text first — a memchr and a memmove a 61-byte line, ~25 of ~200 samples — then
// reversed and translated it in place (~11), two passes over each 1 MiB chunk. When the replace
// drops one ASCII byte, cx_str_striprevtr7 reads the subject once, forward, sixteen bytes a step
// where no dropped byte is among them, and writes each kept byte's translation at its reversed
// place in the answer.

fn ssr_text(n int, seed int, nl int) string {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = if nl > 0 && (i + seed) % nl == nl - 1 { u8(`\n`) } else { u8(`A` + ((i + seed) * 7 + i / 97) % 52) }
	}
	return b.bytestr()
}

fn ssr_table() []u8 {
	mut t := []u8{len: 128, init: u8(index)}
	fr := 'ACGTUMRWSYKVHDBNacgtumrwsykvhdbn'
	to := 'TGCAAKYWSRMBDHVNTGCAAKYWSRMBDHVN'
	for i in 0 .. fr.len {
		t[fr[i]] = to[i]
	}
	return t
}

fn ssr_want(s string, t []u8) string {
	r := s.replace('\n', '')
	mut b := []u8{len: r.len}
	for i in 0 .. r.len {
		b[i] = t[r[r.len - 1 - i]]
	}
	return b.bytestr()
}

// the answer is the kept bytes reversed and translated, at every length, line length and
// alignment around a step; nothing is written past the answer
fn test_the_strip_kernel_answers_the_three_verbs() {
	t := ssr_table()
	for nl in [0, 1, 2, 7, 16, 17, 61, 1000] {
		for n in [0, 1, 15, 16, 17, 31, 32, 33, 61, 122, 1000, 70_001] {
			for seed in [0, 5, 60] {
				s := ssr_text(n, seed, nl)
				want := ssr_want(s, t)
				m := s.len - s.count('\n')
				assert m == want.len
				mut buf := []u8{len: m + 16, init: 0xee}
				r := unsafe { C.cx_str_striprevtr7(&buf[0], usize(m), s.str, usize(n), u8(`\n`), &t[0]) }
				assert r == 0, 'n ${n} nl ${nl}: told a CR or a byte past ASCII'
				assert buf[..m].bytestr() == want, 'n ${n} nl ${nl} seed ${seed}'
				for k in m .. m + 16 {
					assert buf[k] == 0xee, 'n ${n} nl ${nl}: wrote past the answer'
				}
			}
		}
	}
}

// a CR or a byte past ASCII among the kept bytes is told, wherever it is
fn test_the_strip_kernel_tells_a_cr_and_a_byte_past_ascii() {
	t := ssr_table()
	for pos in [0, 3, 15, 16, 40, 60, 999] {
		for bad in [u8(13), 0xc3] {
			mut b := ssr_text(1000, 0, 61).bytes()
			if b[pos] == `\n` {
				continue
			}
			b[pos] = bad
			s := b.bytestr()
			m := s.len - s.count('\n')
			mut buf := []u8{len: m + 1}
			r := unsafe { C.cx_str_striprevtr7(&buf[0], usize(m), s.str, usize(s.len), u8(`\n`), &t[0]) }
			assert r != 0, 'byte ${bad} at ${pos} not told'
		}
	}
}

// str_fstr_revtr takes the one pass when the replace drops one ASCII byte, answers what the three
// verbs answer, never writes its subject; any other replace takes the path before
fn test_fstr_revtr_strips_in_the_one_pass() {
	t := ssr_table()
	fr := 'ACGTUMRWSYKVHDBNacgtumrwsykvhdbn'
	to := 'TGCAAKYWSRMBDHVNTGCAAKYWSRMBDHVN'
	s := ssr_text(70_000, 3, 61)
	keep := s.clone()
	before := g_str_fstr_strip
	got := str_fstr_revtr(s, '\n', '', fr, to) or { panic('no answer') }
	assert got == ssr_want(s, t)
	assert g_str_fstr_strip == before + 1
	assert s == keep
	// no newline at all: the same pass, the subject unwritten
	s2 := ssr_text(5000, 1, 0)
	got2 := str_fstr_revtr(s2, '\n', '', fr, to) or { panic('no answer') }
	assert got2 == ssr_want(s2, t)
	assert s2 == ssr_text(5000, 1, 0)
	// a replace that does not drop one byte: as before
	got3 := str_fstr_revtr(s, 'AC', 'G', fr, to) or { panic('no answer') }
	r3 := s.replace('AC', 'G')
	mut w3 := []u8{len: r3.len}
	for i in 0 .. r3.len {
		w3[i] = t[r3[r3.len - 1 - i]]
	}
	assert got3 == w3.bytestr()
	assert g_str_fstr_strip == before + 2
	// a CR among the kept bytes: none, the caller's three verbs answer
	crs := ssr_text(300, 0, 61).replace_once('A', '\r')
	if crs.contains('\r') {
		assert str_fstr_revtr(crs, '\n', '', fr, to) == none
	}
}
