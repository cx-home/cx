module code

// str_idx_note_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64; profile native-fable-o/o2/st3-sample):
// each 1 MiB chunk was walked three times to learn it is ASCII — utf8_validate at to-string-utf8
// eight bytes a step (~10 ms), then str_idx_build at its first length or slice (~4 ms), and the
// complement again at its own first length. A text checked ASCII where it is made needs neither:
// to-string-utf8 asks ASCII sixty-four bytes a step (str_all_ascii) before the whole decode, and
// it and the fused complement (str_fstr_revtr, whose kernels tell a byte past ASCII) put the
// text's ASCII index in the table, so its first length or slice is a hit.

fn sin_octets(n int, hi bool) []u8 {
	mut b := []u8{len: n}
	for i in 0 .. n {
		b[i] = u8(`A` + (i * 7) % 26)
	}
	if hi {
		// a two-byte code point near the end
		b[n - 3] = 0xc3
		b[n - 2] = 0xa9
	}
	return b
}

// an ASCII text made from a read's octets carries its index: the first length is no build
fn test_to_string_utf8_of_ascii_octets_notes_the_index() {
	for n in [4096, 65_536, 1 << 20] {
		held := bytes_val(sin_octets(n, false))
		assert held.bytes_octets() != none
		t := bytes_stdlib_builtin('bytes-to-string-utf8', [held]) or { panic('no answer') }
		s := t.scalar_value().string_value()
		assert s.len == n
		before := g_str_idx_builds
		ix := str_idx_of(s)
		assert ix.ascii && ix.nrunes == n
		assert g_str_idx_builds == before, 'the ASCII text of ${n} octets was walked again for its index'
	}
}

// a text past ASCII is checked whole as before and indexed at its first use; bad octets are
// the error they were
fn test_octets_past_ascii_decode_as_before() {
	held := bytes_val(sin_octets(8192, true))
	t := bytes_stdlib_builtin('bytes-to-string-utf8', [held]) or { panic('no answer') }
	s := t.scalar_value().string_value()
	before := g_str_idx_builds
	ix := str_idx_of(s)
	assert !ix.ascii && ix.nrunes == 8191
	assert g_str_idx_builds == before + 1
	mut bad := sin_octets(8192, false)
	bad[5000] = 0xc3
	e := bytes_stdlib_builtin('bytes-to-string-utf8', [bytes_val(bad)]) or { panic('no answer') }
	assert is_err_node(e), 'a lone lead byte was not refused'
	mut bad2 := sin_octets(8192, false)
	bad2[8191] = 0xff
	e2 := bytes_stdlib_builtin('bytes-to-string-utf8', [bytes_val(bad2)]) or { panic('no answer') }
	assert is_err_node(e2)
}

// the fused complement's answer carries its index too
fn test_the_fused_complement_notes_the_index() {
	mut src := []u8{}
	for i in 0 .. 70_000 {
		src << if i % 61 == 60 { u8(`\n`) } else { u8(`A` + (i * 3) % 20) }
	}
	s := src.bytestr()
	got := str_fstr_revtr(s, '\n', '', 'ACGTUMRWSYKVHDBNacgtumrwsykvhdbn', 'TGCAAKYWSRMBDHVNTGCAAKYWSRMBDHVN') or {
		panic('no answer')
	}
	before := g_str_idx_builds
	ix := str_idx_of(got)
	assert ix.ascii && ix.nrunes == got.len
	assert g_str_idx_builds == before, 'the complement was walked again for its index'
}
