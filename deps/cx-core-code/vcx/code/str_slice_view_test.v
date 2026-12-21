module code

// str_slice_view_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64: 0.25-0.27 s against Go's 0.19-0.21,
// sys 0.10-0.12 against 0.05 — ~60 k page reclaims against Go's 10.6 k). Each 1 MiB chunk made
// four new texts of a MiB: the read, the complement, the slice of its whole lines and their join.
// The slice copied the lines out of the complement only to be read once by the join. A slice of a
// long ASCII text that runs to its end is the subject's own bytes from the start on — its end and
// its terminating zero are the subject's — so it answers them where they are (the collector keeps
// the subject while a pointer into it lives). Any other slice copies, as before.

fn ssv_text(n int) string {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(`A` + (i * 7 + i / 61) % 26)
	}
	return b.bytestr()
}

// a suffix of a long ASCII text is its subject's bytes where they are, the same text a copy is
fn test_a_long_ascii_suffix_is_the_subjects_bytes() {
	s := ssv_text(1 << 20)
	for start in [2, 61, 1000, 1 << 19] {
		before := g_str_slice_view
		got := str_slice_text(s, start, s.len)
		assert got == s[start - 1..], 'the suffix from ${start} is not the copy'
		assert got.len == s.len - start + 1
		assert voidptr(got.str) == voidptr(unsafe { s.str + start - 1 }), 'the suffix from ${start} was copied, not answered where it is'
		assert unsafe { got.str[got.len] } == 0, 'the suffix is not terminated'
		assert g_str_slice_view == before + 1
	}
	// an end past the text is its end
	got := str_slice_text(s, 5, s.len + 100)
	assert voidptr(got.str) == voidptr(unsafe { s.str + 4 })
	assert got == s[4..]
	// the whole text is the text
	all := str_slice_text(s, 1, s.len)
	assert voidptr(all.str) == voidptr(s.str)
}

// a slice that stops before the end, a short suffix of a long text (it would keep the whole text
// alive for a little of it), a short text, a text past ASCII: each copies, the same answers
fn test_any_other_slice_copies() {
	s := ssv_text(1 << 20)
	before := g_str_slice_view
	mid := str_slice_text(s, 10, s.len - 1)
	assert mid == s[9..s.len - 1]
	assert voidptr(mid.str) != voidptr(unsafe { s.str + 9 })
	tail := str_slice_text(s, s.len - 99, s.len)
	assert tail == s[s.len - 100..]
	assert voidptr(tail.str) != voidptr(unsafe { s.str + s.len - 100 })
	short := ssv_text(300)
	st := str_slice_text(short, 2, short.len)
	assert st == short[1..]
	u := 'é' + ssv_text(1 << 18)
	us := str_slice_text(u, 3, u.len)
	assert us == u[3..]
	assert g_str_slice_view == before, 'a slice that is not a long ASCII suffix was answered in place'
	// the subject is never written
	assert s == ssv_text(1 << 20)
}

// the shares outlive the subject's own name: a collection while only the suffix is held keeps
// the bytes
fn test_a_suffix_keeps_its_bytes_through_a_collection() {
	mut kept := []string{}
	for k in 0 .. 8 {
		s := ssv_text((1 << 18) + k)
		kept << str_slice_text(s, 3, s.len)
	}
	gc_collect()
	for _ in 0 .. 64 {
		_ := ssv_text(1 << 18)
	}
	gc_collect()
	for k in 0 .. 8 {
		assert kept[k] == ssv_text((1 << 18) + k)[2..], 'suffix ${k} lost its bytes'
	}
}
