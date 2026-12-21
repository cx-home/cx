module code

// native_rec_index_test.v — https://github.com/cx-home/cx-core-code/issues/268:
// OUT reads its unit records where they lie, and a record's host sites share
// the types they have in common.
//
// native_rec_take copied the records text out of the image (cstring_to_vstring),
// then every line of it (split_into_lines), then each line's identity and
// record (two substrings): 15.5 KB of records were 47 KB allocated at
// reverse-complement's first native call. And each host site's types were
// parsed into types of their own — 240 of 160 bytes for a unit of 99 sites
// that holds five different ones (38 KB). An allocation census of a built
// reverse-complement (lldb, box-2 arm64) reads both, of 265 KB after its
// first record take.

fn nri_text(n int) string {
	mut lines := []string{cap: n}
	for i in 0 .. n {
		lines << 'h${i:016x}/1/1/false/s,/s//-\t${u64(i) + 0x1000:016x};1:oF0;N0;H1;' +
			'3:eff7:io:open'.repeat(20)
	}
	return lines.join('\n') + '\n'
}

fn test_the_records_are_indexed_where_they_lie() {
	text := nri_text(200)
	mut want := map[string]string{}
	for line in text.split_into_lines() {
		if idx := line.index('\t') {
			want[line[..idx]] = line[idx + 1..]
		}
	}
	mut warm := map[string]string{}
	native_rec_index(nri_text(3), mut warm)
	mut got := map[string]string{}
	a0 := gc_total_allocated()
	native_rec_index(text, mut got)
	used := gc_total_allocated() - a0
	println('native_rec_index: ${text.len} bytes of records (200) indexed in ${used} bytes')
	assert got.len == 200
	assert got == want
	// each record is a view of the text: its bytes are the text's own
	first := got['h0000000000000000/1/1/false/s,/s//-'] or { panic('no first record') }
	assert u64(first.str) > u64(text.str) && u64(first.str) < u64(text.str) + u64(text.len), 'a record is a view into the records text'
	assert used < u64(text.len) / 2, 'indexing ${text.len} bytes of records allocated ${used} bytes: the lines are copied (the index holds views of the image\'s text)'
	// a line with no tab, and an empty text, index nothing
	mut none_ := map[string]string{}
	native_rec_index('no tab here\n\n', mut none_)
	native_rec_index('', mut none_)
	assert none_.len == 0
	// a last line with no newline is read
	mut last := map[string]string{}
	native_rec_index('a\tb\nc\td', mut last)
	assert last == {
		'a': 'b'
		'c': 'd'
	}
}

fn test_a_records_host_sites_share_their_common_types() {
	seeds := '1:s1:i1:s#1:o1:o#1:o1:s0:9:r{1:a=i;}9:r{1:a=i;}'
	mut p := NSeedParser{
		s: seeds
	}
	s1 := p.rec_ty() or { panic('s') }
	i1 := p.rec_ty() or { panic('i') }
	s2 := p.rec_ty() or { panic('s') }
	on1 := p.rec_ty() or { panic('#o') }
	o1 := p.rec_ty() or { panic('o') }
	on2 := p.rec_ty() or { panic('#o') }
	s3 := p.rec_ty() or { panic('s') }
	nil1 := p.rec_ty() or { panic('empty') }
	r1 := p.rec_ty() or { panic('r') }
	r2 := p.rec_ty() or { panic('r') }
	assert p.i == seeds.len
	assert s1.k == .str && i1.k == .i64_ && o1.k == .opq && !o1.num && on1.k == .opq && on1.num
	assert voidptr(s1) == voidptr(s2) && voidptr(s2) == voidptr(s3), 'the three string types are one'
	assert voidptr(on1) == voidptr(on2) && voidptr(on1) != voidptr(o1), 'a number-opaque type is its own, shared with its like'
	assert isnil(nil1)
	assert r1.k == .rec && r1.keys == ['a'] && voidptr(r1) == voidptr(r2)
	// a unit's worth: 240 types of five kinds
	mut b := []string{cap: 240}
	for j in 0 .. 240 {
		b << ['1:s', '1:i', '1:o', '#1:o', '1:b'][j % 5]
	}
	mut q := NSeedParser{
		s: b.join('')
	}
	a0 := gc_total_allocated()
	for _ in 0 .. 240 {
		q.rec_ty() or { panic('ty') }
	}
	used := gc_total_allocated() - a0
	println('native_rec_index: 240 host-site types (${sizeof(NTy)} bytes a type) read in ${used} bytes')
	assert used < 240 * u64(sizeof(NTy)) / 4, '240 host-site types of five kinds allocated ${used} bytes: a type of its own for each (${sizeof(NTy)} bytes a type)'
}
