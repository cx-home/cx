module code

import cx
import time

// str_ascii_kernels_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port: cx build --native, box-2 arm64, 1.46 s / 220 MB against Go's 0.20 s /
// 162 MB). A sample of its run (1,230 ms of user time over 254 MB read a 1 MiB chunk at a time):
// [$str:count $text '>'] a chunk walked the text a byte at a time (rune_count, 99 ms); every
// [$str:length] / [$str:slice] of a chunk asked 'is it ASCII' a byte at a time (str_idx_build,
// 93 ms); [$str:reverse] wrote a byte a step; and [$str:join [$str:chunks $text 60] "\n"] pulled
// 17,476 pieces a chunk through the iterator, each a string value pushed onto a list, then joined
// (host_pull_next + iter_pull_step + Array_string_join, ~180 ms).

fn sak_text(n int) string {
	line := 'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGGGAGGCCGAGGCGGGCGGA\n'
	mut b := []u8{cap: n + line.len}
	for b.len < n {
		b << line.bytes()
	}
	return b[..n].bytestr()
}

fn sak_min_ns(f fn () int) i64 {
	mut best := i64(max_i64)
	for _ in 0 .. 9 {
		t0 := time.sys_mono_now()
		f()
		d := i64(time.sys_mono_now() - t0)
		if d < best {
			best = d
		}
	}
	return best
}

// the count a byte at a time: the reference answer
fn sak_count_ref(s string, needle string) int {
	if needle.len == 0 {
		return 0
	}
	mut n := 0
	mut i := 0
	for i + needle.len <= s.len {
		if s[i..i + needle.len] == needle {
			n++
			i += needle.len
		} else {
			i++
		}
	}
	return n
}

fn test_count_answers_as_before() {
	for s in ['', 'a', '>', '>>', 'a>b>c', '>ONE\nACGT\n>TWO\n', 'aaaa', 'héllo wörld é', 'ﬁ straße ß', 'ab\nab\n\n',
		sak_text(1000) + '>' + sak_text(77) + '>'] {
		for needle in ['', '>', '\n', 'a', 'aa', 'é', 'ß', 'ab', 'GG', 'x'] {
			assert rune_count(s, needle) == sak_count_ref(s, needle), 'count of ${needle} in a text of ${s.len} bytes'
		}
	}
	got := strings_stdlib_builtin('str-count', [cx.mk_string('a>b>c>'), cx.mk_string('>')]) or { panic('no answer') }
	assert got.scalar_value().int_value() == 3
}

// the bar: counting a letter in 16 MiB of text that holds it once costs no more than 4x a memchr
// over the text (before: a byte a step, 8x and more)
fn test_count_of_one_byte_costs_a_sweep() {
	s := sak_text(16 * 1024 * 1024 - 1) + '>'
	got := sak_min_ns(fn [s] () int {
		return rune_count(s, '>')
	})
	ref := sak_min_ns(fn [s] () int {
		return unsafe { int(&u8(C.memchr(s.str, `>`, s.len)) - s.str) }
	})
	assert rune_count(s, '>') == 1
	assert got <= ref * 4, 'count of one byte in 16 MiB: ${got / 1000} us against memchr ${ref / 1000} us'
}

// https://github.com/cx-home/cx-private/issues/2052: reverse-complement's streaming port counts the
// newlines of each 1 MiB chunk ([$str:count $mine "\n"]: one every 61 bytes) — a memchr a find
// was a call every 61 bytes (a sample of in25m: _platform_memchr 12 of ~40 ms of the run). Once
// the finds come dense the rest of the text is counted sixteen bytes a step (cx_str_count_byte);
// a sparse byte keeps its memchr sweep. The answers are the reference's wherever the finds turn
// dense or sparse. (No time bar here: this file is built without the optimizer, where the
// stepped count is slower than a memchr a find; cx's own build reads the port's user time
// 0.11 s -> 0.07-0.09 s for in25m.)
fn test_a_dense_count_answers_as_before() {
	dense := sak_text(40000)
	sparse := 'x'.repeat(30000) + '>' + 'x'.repeat(30000) + '>'
	for s in [dense, sparse + dense, dense + sparse, '\n'.repeat(5000), 'ab'.repeat(3000),
		dense[..977], 'G'.repeat(15) + 'x'.repeat(5000) + 'G', 'G'.repeat(16) + 'x'.repeat(5000) + 'G',
		'G'.repeat(17) + 'x'.repeat(5000) + 'G'] {
		for needle in ['\n', 'G', 'x', '>', 'a', 'b', 'C'] {
			assert rune_count(s, needle) == sak_count_ref(s, needle), 'count of ${needle.bytes()} in a text of ${s.len} bytes'
		}
	}
	c0 := g_str_count_dense
	assert rune_count(dense, '\n') == sak_count_ref(dense, '\n')
	assert g_str_count_dense == c0 + 1, 'a newline every 61 bytes was counted a memchr a find'
	assert rune_count(sparse, '>') == 2
	assert g_str_count_dense == c0 + 1, 'two finds in 60,000 bytes left the memchr sweep'
}

fn test_all_ascii_reads_every_byte() {
	for n in [0, 1, 7, 8, 9, 31, 32, 33, 63, 64, 65, 127, 128, 129, 1000] {
		s := sak_text(n)
		assert str_all_ascii(s), 'ASCII text of ${n} bytes'
		assert str_bytes_ascii(s)
		for at in [0, 1, 7, 8, 31, 32, 63, 64, 65, n / 2, n - 2, n - 1] {
			if at < 0 || at >= n {
				continue
			}
			mut b := s.bytes()
			b[at] = 0x80
			assert !str_all_ascii(b.bytestr()), '0x80 at ${at} of ${n}'
			b[at] = 0xff
			assert !str_all_ascii(b.bytestr()), '0xff at ${at} of ${n}'
			assert !str_bytes_ascii(b.bytestr())
		}
	}
	// the index of a long text knows it the same way
	assert str_idx_build(sak_text(5000)).ascii
	ix := str_idx_build(sak_text(5000) + 'é')
	assert !ix.ascii && ix.nrunes == 5001
}

fn sak_reverse_ref(s string) string {
	mut b := s.bytes()
	b.reverse_in_place()
	return b.bytestr()
}

fn test_reverse_answers_as_before() {
	for n in [0, 1, 2, 7, 8, 9, 15, 16, 17, 23, 24, 25, 60, 61, 127, 1000, 4097] {
		s := sak_text(n)
		assert str_reverse_bytes(s) == sak_reverse_ref(s), 'bytes of ${n} reversed'
		got := strings_stdlib_builtin('str-reverse', [cx.mk_string(s)]) or { panic('no answer') }
		assert got.scalar_value().string_value() == sak_reverse_ref(s), 'reverse of ${n} bytes'
	}
	// a cluster stays whole: CR LF, a combining mark, a wide letter
	for pair in [['a\r\nb', 'b\r\na'], ['Würst', 'tsrüW'], ['héllo', 'olléh'], ['', '']] {
		got := strings_stdlib_builtin('str-reverse', [cx.mk_string(pair[0])]) or { panic('no answer') }
		assert got.scalar_value().string_value() == pair[1], 'reverse of ${pair[0]}'
	}
}

fn sak_join(s string, k int, sep string) cx.Node {
	ch := strings_stdlib_builtin('str-chunks', [cx.mk_string(s), cx.mk_int(k)]) or { panic('no chunks') }
	return strings_stdlib_builtin('str-join', [ch, cx.mk_string(sep)]) or { panic('no join') }
}

fn sak_join_ref(s string, k int, sep string) string {
	if k < 1 {
		return ''
	}
	rs := s.runes()
	mut parts := []string{}
	for i := 0; i < rs.len; i += k {
		end := if i + k < rs.len { i + k } else { rs.len }
		parts << rs[i..end].string()
	}
	return parts.join(sep)
}

// the join of a text's chunks is written in one pass: no piece is made
fn test_join_of_chunks_is_one_pass() {
	c0 := g_str_join_chunks
	mut asked := u64(0)
	for n in [1, 2, 59, 60, 61, 119, 120, 121, 1000, 4097] {
		for k in [1, 2, 60, 61, 5000] {
			for sep in ['\n', '', ', ', 'é'] {
				s := sak_text(n)
				got := sak_join(s, k, sep)
				assert got.scalar_value().string_value() == sak_join_ref(s, k, sep), 'join of chunks ${k} of ${n} by ${sep}'
				asked++
			}
		}
	}
	assert g_str_join_chunks - c0 == asked, 'one pass counted ${g_str_join_chunks - c0} of ${asked}'
	// other texts and sizes answer as before, by the pieces
	c1 := g_str_join_chunks
	for s in ['', 'héllo wörld', 'ﬁ straße ß']  {
		for k in [0, -1, 1, 2, 3, 60] {
			got := sak_join(s, k, '\n')
			assert got.scalar_value().string_value() == sak_join_ref(s, k, '\n'), 'join of chunks ${k} of ${s}'
		}
	}
	assert g_str_join_chunks == c1
	// the chunks still walk after a join read them, and a walked sequence joins as it did
	s := sak_text(200)
	ch := strings_stdlib_builtin('str-chunks', [cx.mk_string(s), cx.mk_int(60)]) or { panic('no chunks') }
	j1 := strings_stdlib_builtin('str-join', [ch, cx.mk_string('|')]) or { panic('no join') }
	items := iterate(ch)
	assert items.len == 4 && items[3].scalar_value().string_value() == s[180..]
	j2 := strings_stdlib_builtin('str-join', [ch, cx.mk_string('|')]) or { panic('no join') }
	assert j1.scalar_value().string_value() == j2.scalar_value().string_value()
	assert j1.scalar_value().string_value() == sak_join_ref(s, 60, '|')
	// a member that is no text still refuses by its place, an err member is the answer
	bad := strings_stdlib_builtin('str-join', [cx.mk_int(3), cx.mk_string(',')]) or { cx.mk_null() }
	assert !bad.is_scalar_node() || !bad.scalar_value().is_string()
}

// the bar: the join of 16 MiB cut at 60 costs no more than a third of the pieces walked and joined
// (before: it was that walk — a string value a piece through the iterator, pushed, then joined)
fn test_join_of_chunks_costs_a_pass() {
	s := sak_text(16 * 1024 * 1024)
	got := sak_min_ns(fn [s] () int {
		return sak_join(s, 60, '\n').scalar_value().string_value().len
	})
	ref := sak_min_ns(fn [s] () int {
		ch := strings_stdlib_builtin('str-chunks', [cx.mk_string(s), cx.mk_int(60)]) or { panic('no chunks') }
		mut parts := []string{cap: s.len / 60 + 1}
		for it in iterate(ch) {
			parts << it.scalar_value().string_value()
		}
		return parts.join('\n').len
	})
	assert got * 3 <= ref, 'join of chunks of 16 MiB: ${got / 1000} us against the pieces walked and joined ${ref / 1000} us'
}
