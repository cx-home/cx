module cx

// dict_seal_rule_test.v: the seal's dictionary cost rule is judged on a full chunk of rows, not on
// a load's short first piece (https://github.com/cx-home/cx-core-code/issues/270, design slice 1):
// a column of 100,000 distinct 12-byte strings, drawn at random, sealed as a first piece of 5,000
// rows and then as full chunks, is a dictionary in every chunk and reads one dictionary. And a
// sealed int chunk keeps the bounds it picked its width from.

fn dsr_key(x u32) string {
	return 'id' + '${x:010}'
}

fn test_a_short_first_piece_keeps_the_dictionary() {
	mut t := new_text_columns(1)
	mut rng := u32(2463534242)
	mut want := []string{}
	mut chunks := []&Column{}
	for piece in [5000, chunk_rows_max, chunk_rows_max, chunk_rows_max] {
		for _ in 0 .. piece {
			rng ^= rng << 13
			rng ^= rng >> 17
			rng ^= rng << 5
			s := dsr_key(rng % 100000)
			assert s.len == 12
			want << s
			t.push(0, s.str, s.len)
		}
		chunks << t.sealed(0)
		t.drain(dict_entries_max)
	}
	mut at := 0
	last := chunks.last().dictionary() or { panic('the last chunk has no dictionary') }
	for k, c in chunks {
		assert c.kind() == .dict, 'chunk ${k} is ${c.kind()}, not a dictionary'
		d := c.dictionary() or { panic('chunk ${k}: no dictionary') }
		// one dictionary for the list: each chunk reads it as it stood at the seal, a prefix of
		// the last chunk's
		assert d.len() <= last.len()
		for e in 0 .. d.len() {
			assert d.text_at(e) == last.text_at(e), 'chunk ${k} reads a second dictionary'
		}
		for i in 0 .. c.len() {
			assert d.text_at(c.dict_index(i)) == want[at]
			at++
		}
	}
	assert at == want.len
}

fn test_a_sealed_int_chunk_keeps_its_bounds() {
	mut b := new_record_list_builder()
	sh := mk_map_shape_strings(['v', 'w']) or { panic('no shape') }
	for x in [i64(7), -3, 40000, 12] {
		assert b.push_record(mk_shaped_map(sh, [mk_int(x), mk_int(1)]))
	}
	l := b.finish()
	c := l.chunks[0].col(0)
	assert c.kind() == .integer
	lo, hi := c.int_bounds() or { panic('a sealed int chunk has no bounds') }
	assert lo <= -3 && hi >= 40000
	assert lo >= -3 && hi <= 40000
	o := column_of_ints([i64(5), 9, -2])
	lo2, hi2 := o.int_bounds() or { panic('column_of_ints has no bounds') }
	assert lo2 == -2 && hi2 == 9
}

// dsr_range seals one load range of column texts `want` the way a fused load range does: pieces of
// `pieces` rows, the last sealed with sealed_end, and — the moment the column leaves its
// dictionary (dict_left turns true at a seal) — the range's chunks sealed before re-sealed as
// utf8 (as_utf8): within a range a text column is a dictionary in every chunk or utf8 in every
// chunk (cx-core-code#270 R1, ARM B completed).
fn dsr_range(want []string, pieces []int) []&Column {
	mut t := new_text_columns(1)
	mut chunks := []&Column{}
	mut at := 0
	mut left := false
	for k, piece in pieces {
		for _ in 0 .. piece {
			s := want[at]
			t.push(0, s.str, s.len)
			at++
		}
		chunks << if k == pieces.len - 1 { t.sealed_end(0) } else { t.sealed(0) }
		if !left && t.dict_left(0) {
			left = true
			for e in 0 .. chunks.len - 1 {
				chunks[e] = chunks[e].as_utf8()
			}
		}
		t.drain(max_int)
	}
	assert at == want.len
	return chunks
}

// dsr_reads checks the chunks read back `want`, row by row, nulls none
fn dsr_reads(chunks []&Column, want []string) {
	mut at := 0
	for c in chunks {
		for i in 0 .. c.len() {
			got := if c.kind() == .dict {
				d := c.dictionary() or { panic('no dictionary') }
				d.text_at(c.dict_index(i))
			} else {
				c.text_at(i)
			}
			assert got == want[at], 'row ${at}: ${got} != ${want[at]}'
			at++
		}
	}
	assert at == want.len
}

// cx-core-code#270 R1: a column's last seal judges the rule however few rows it had, and a column
// that leaves its dictionary leaves it for its whole range — 12,000 distinct texts in two pieces
// and 70,000 in three are utf8 in every chunk; 70,000 rows of 2,000 values are the dictionary in
// every chunk, one dictionary
fn test_a_range_that_leaves_its_dictionary_leaves_it_in_every_chunk() {
	mut u12 := []string{}
	for i in 0 .. 12000 {
		u12 << 'Customer#${i:09}'
	}
	c12 := dsr_range(u12, [5000, 7000])
	assert c12.len == 2
	for k, c in c12 {
		assert c.kind() == .utf8, '12,000 distinct texts, chunk ${k}: ${c.kind()}'
	}
	dsr_reads(c12, u12)
	mut u70 := []string{}
	for i in 0 .. 70000 {
		u70 << 'Customer#${i:09}'
	}
	c70 := dsr_range(u70, [5000, 57344, 7656])
	assert c70.len == 3
	for k, c in c70 {
		assert c.kind() == .utf8, '70,000 distinct texts, chunk ${k}: ${c.kind()}'
	}
	dsr_reads(c70, u70)
	mut v70 := []string{}
	for i in 0 .. 70000 {
		v70 << 'id${(i * 7919) % 2000:06}'
	}
	d70 := dsr_range(v70, [5000, 57344, 7656])
	last := d70.last().dictionary() or { panic('70,000 rows of 2,000 values: the last chunk has no dictionary') }
	assert last.len() == 2000
	for k, c in d70 {
		assert c.kind() == .dict, '70,000 rows of 2,000 values, chunk ${k}: ${c.kind()}'
		d := c.dictionary() or { panic('chunk ${k}: no dictionary') }
		for e in 0 .. d.len() {
			assert d.text_at(e) == last.text_at(e), 'chunk ${k} reads a second dictionary'
		}
	}
	dsr_reads(d70, v70)
	// a range of few values still keeps its dictionary at its last seal
	mut f := new_text_columns(1)
	for i in 0 .. 12000 {
		s := 'id${i % 100:03}'
		f.push(0, s.str, s.len)
	}
	few := f.sealed_end(0)
	assert few.kind() == .dict, 'a short range of 100 values: ${few.kind()}'
	assert !f.dict_left(0)
}

// a null and an absent cell of a dictionary chunk re-sealed as utf8 stay null / absent
fn test_as_utf8_keeps_nulls_and_absences() {
	mut b := new_record_list_builder()
	sh := mk_map_shape_strings(['s', 'k']) or { panic('no shape') }
	// a record without key s (a shape needs two keys): s reads absent there
	sk := mk_map_shape_strings(['k', 'z']) or { panic('no shape k, z') }
	for i in 0 .. 300 {
		v := if i % 7 == 0 { mk_null() } else { mk_string('v${i % 5}') }
		if i % 11 == 0 {
			assert b.push_record(mk_shaped_map(sk, [mk_int(i), mk_int(0)]))
		} else {
			assert b.push_record(mk_shaped_map(sh, [v, mk_int(i)]))
		}
	}
	l := b.finish()
	mut seen := 0
	for ch in l.chunks {
		if !ch.is_records() {
			continue
		}
		mut js := -1
		for j, k in ch.keys() {
			if k.key_str() == 's' {
				js = j
			}
		}
		if js < 0 {
			continue
		}
		c := ch.col(js)
		if c.kind() != .dict {
			continue
		}
		seen++
		u := c.as_utf8()
		assert u.kind() == .utf8
		assert u.len() == c.len()
		for i in 0 .. c.len() {
			assert u.present_at(i) == c.present_at(i)
			assert u.valid_at(i) == c.valid_at(i)
			if c.present_at(i) && c.valid_at(i) {
				d := c.dictionary() or { panic('') }
				assert u.text_at(i) == d.text_at(c.dict_index(i))
			}
		}
	}
	assert seen > 0, 'no dictionary chunk of s to re-seal'
}

// every builder's last seal judges: a record list under one chunk of distinct texts, finished,
// is utf8 (RecordListBuilder.finish), a list of few values a dictionary
fn test_a_record_list_finish_judges_its_last_chunk() {
	mut b := new_record_list_builder()
	sh := mk_map_shape_strings(['name', 'grp']) or { panic('no shape') }
	for i in 0 .. 12000 {
		assert b.push_record(mk_shaped_map(sh, [mk_string('Customer#${i:09}'), mk_string('g${i % 10}')]))
	}
	l := b.finish()
	assert l.chunks.len == 1
	assert l.chunks[0].col(0).kind() == .utf8, 'a one-chunk list of distinct names: ${l.chunks[0].col(0).kind()}'
	assert l.chunks[0].col(1).kind() == .dict, 'a one-chunk list of 10 values: ${l.chunks[0].col(1).kind()}'
}
