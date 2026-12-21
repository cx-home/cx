module cx

// columns_test.v: shaped record lists in Arrow's columnar layout (columns.v, columns_value.v;
// cx-core-data#76). A record read from a chunk is the same value as the map that was put, to every
// reader; the buffers are the layout the design names.

fn col_shape(names []string) &MapShape {
	return mk_map_shape_strings(names) or { panic('no shape') }
}

// same_node: the same value to every reader. node_flag_shaped is how a map is stored (a
// record read from a chunk is a ShapedMap, the map that was put a plain one; cx-core-data#91),
// not part of its value (runtime_representation.md §2), so the flags compare without it.
fn same_node(a Node, b Node) {
	assert a.nkind == b.nkind
	assert a.flags & ~node_flag_shaped == b.flags & ~node_flag_shaped
	assert a.str() == b.str()
	assert cx_emit_node_str(a, true) == cx_emit_node_str(b, true)
	ca := cx_node_canonical(a) or { panic(err.msg()) }
	cb := cx_node_canonical(b) or { panic(err.msg()) }
	assert ca == cb
}

fn row_vals(i int) []Node {
	return [
		mk_int(i64(i) * 7 - 3),
		if i % 5 == 0 {
			mk_null()
		} else {
			mk_float(f64(i) + 0.25)
		},
		mk_string('s${i % 13}'),
		mk_bool(i % 2 == 0),
	]
}

fn test_typed_columns_read_back_every_cell_and_record() {
	sh := col_shape(['a', 'b', 'c', 'd'])
	mut b := new_chunk_builder(sh)
	n := 3000
	for i in 0 .. n {
		assert b.push(row_vals(i))
	}
	ch := b.seal()
	assert ch.rows == n
	assert ch.col(0).kind() == .integer
	assert ch.col(0).width() == 2 // -3 .. 20990
	assert ch.col(1).kind() == .float64
	assert ch.col(2).kind() == .dict // 13 distinct strings
	assert ch.col(2).width() == 1
	assert ch.col(3).kind() == .boolean
	assert ch.col(1).null_count() == 600
	for j in 0 .. 4 {
		assert u64(ch.col(j).values_ptr()) % 64 == 0
	}
	for i in 0 .. n {
		vs := row_vals(i)
		for j in 0 .. 4 {
			c := ch.cell(i, j) or { panic('absent ${i} ${j}') }
			assert c.skind == vs[j].skind
			same_node(c, vs[j])
		}
		if i % 97 == 0 {
			same_node(ch.record(i), mk_shaped_map(sh, vs))
		}
	}
	// The builder starts empty again on the same shape, and a second chunk reuses its buffers.
	assert b.rows() == 0
	assert b.push(row_vals(1))
	ch2 := b.seal()
	same_node(ch2.record(0), mk_shaped_map(sh, row_vals(1)))
}

fn test_integer_width_is_the_narrowest_that_holds_the_chunk() {
	sh := col_shape(['w1', 'w2', 'w4', 'w8'])
	mut b := new_chunk_builder(sh)
	vals := [
		[mk_int(-128), mk_int(-32768), mk_int(-2147483648), mk_int(-9223372036854775807 - 1)],
		[mk_int(127), mk_int(32767), mk_int(2147483647), mk_int(9223372036854775807)],
		[mk_int(0), mk_null(), mk_int(5), mk_int(-1)],
	]
	for v in vals {
		assert b.push(v)
	}
	ch := b.seal()
	assert ch.col(0).width() == 1
	assert ch.col(1).width() == 2
	assert ch.col(2).width() == 4
	assert ch.col(3).width() == 8
	for i, v in vals {
		for j in 0 .. 4 {
			same_node(ch.cell(i, j) or { panic('absent') }, v[j])
		}
	}
	// A sealed buffer holds the layout and no slack: 3 one-byte values, padded to 64 bytes.
	assert ch.col(0).buffer_bytes() == 64
}

fn test_string_carried_kinds_keep_their_ascription() {
	sh := col_shape(['d', 'k'])
	mut b := new_chunk_builder(sh)
	d0 := mk_scalar(.date_type, sv_string('2026-10-20'))
	d1 := mk_scalar(.date_type, sv_string('2026-10-21'))
	assert b.push([d0, mk_string('x')])
	assert b.push([d1, mk_string('')])
	ch := b.seal()
	assert ch.col(0).scalar_type() == .date_type
	c0 := ch.cell(0, 0) or { panic('absent') }
	assert c0.scalar_kind() == .date_type
	same_node(c0, d0)
	same_node(ch.cell(1, 1) or { panic('absent') }, mk_string(''))
}

fn test_atoms_are_a_dictionary_and_many_distinct_strings_are_plain() {
	sh := col_shape(['a', 'u', 'l'])
	mut b := new_chunk_builder(sh)
	// a full chunk: the seal's cost rule is judged only once the dictionary has had one
	// (cx-core-code#270; a shorter seal keeps it, dict_seal_rule_test.v)
	n := chunk_rows_max
	for i in 0 .. n {
		at := mk_atom('k${i % 3}') or { panic(err.msg()) }
		assert b.push([at, mk_string('unique-${i}'), mk_string('id${i % 100:03}')])
	}
	ch := b.seal()
	assert ch.col(0).kind() == .dict
	assert ch.col(0).width() == 1
	d := ch.col(0).dictionary() or { panic('no dictionary') }
	assert d.len() == 3
	assert ch.col(1).kind() == .utf8
	assert ch.col(2).kind() == .dict
	for i in 0 .. n {
		at := mk_atom('k${i % 3}') or { panic(err.msg()) }
		same_node(ch.cell(i, 0) or { panic('absent') }, at)
		same_node(ch.cell(i, 1) or { panic('absent') }, mk_string('unique-${i}'))
		same_node(ch.cell(i, 2) or { panic('absent') }, mk_string('id${i % 100:03}'))
	}
	// Even a dictionary of mostly-distinct atoms stays a dictionary (L89).
	mut b2 := new_chunk_builder(col_shape(['a', 'x']))
	for i in 0 .. 3000 {
		at := mk_atom('k${i}') or { panic(err.msg()) }
		assert b2.push([at, mk_int(1)])
	}
	assert b2.seal().col(0).kind() == .dict
}

fn dec(neg bool, scale i32, mant u64) Node {
	return mk_decimal_fix(DecFix{
		neg:   neg
		scale: scale
		mant:  mant
	})
}

fn test_decimals_of_one_scale_are_decimal128() {
	sh := col_shape(['p', 'q'])
	mut b := new_chunk_builder(sh)
	ps := [dec(false, 2, 110), dec(true, 2, 12345), dec(false, 2, 0),
		mk_null(), dec(true, 2, 18446744073709551615), dec(false, 2, 18446744073709551615)]
	qs := [dec(false, 2, 1), dec(false, 3, 1), dec(false, 2, 7),
		dec(false, 0, 9), mk_null(), mk_string('x')]
	for i in 0 .. ps.len {
		assert b.push([ps[i], qs[i]])
	}
	ch := b.seal()
	assert ch.col(0).kind() == .decimal128
	assert ch.col(1).kind() == .dense_union // three scales and a string
	for i in 0 .. ps.len {
		same_node(ch.cell(i, 0) or { panic('absent') }, ps[i])
		same_node(ch.cell(i, 1) or { panic('absent') }, qs[i])
	}
}

fn test_nested_lists_and_maps_are_list_and_struct_columns() {
	sh := col_shape(['tags', 'loc'])
	mut b := new_chunk_builder(sh)
	mut put := [][]Node{}
	for i in 0 .. 200 {
		tags := mk_array_node(ArrayNode{
			items: [mk_string('t${i % 4}'), mk_int(i64(i))][..i % 3]
		})
		mut es := [mk_entry('x', mk_float(f64(i) / 4)), mk_entry('y', mk_int(i64(-i)))]
		if i % 7 == 0 {
			es = [mk_entry('x', mk_null())] // y absent
		}
		if i % 11 == 0 {
			es << mk_entry('z', mk_bool(true)) // a new key: a new field
		}
		loc := if i % 13 == 0 { mk_null() } else { mk_map(es) }
		put << [tags, loc]
		assert b.push([tags, loc])
	}
	ch := b.seal()
	assert ch.col(0).kind() == .list
	assert ch.col(1).kind() == .struct_col
	assert ch.col(1).children().len == 3
	for i in 0 .. put.len {
		same_node(ch.cell(i, 0) or { panic('absent') }, put[i][0])
		same_node(ch.cell(i, 1) or { panic('absent') }, put[i][1])
		same_node(ch.record(i), mk_shaped_map(sh, put[i]))
	}
}

fn test_a_nested_map_in_another_key_order_is_kept_whole() {
	sh := col_shape(['m', 'n'])
	mut b := new_chunk_builder(sh)
	m0 := mk_map([mk_entry('a', mk_int(1)), mk_entry('b', mk_int(2))])
	m1 := mk_map([mk_entry('b', mk_int(3)), mk_entry('a', mk_int(4))])
	assert b.push([m0, mk_int(0)])
	assert b.push([m1, mk_int(1)])
	ch := b.seal()
	assert ch.col(0).kind() == .dense_union
	same_node(ch.cell(0, 0) or { panic('absent') }, m0)
	same_node(ch.cell(1, 0) or { panic('absent') }, m1)
}

fn test_a_disagreeing_kind_makes_a_dense_union_and_keeps_every_value() {
	sh := col_shape(['v', 'w'])
	mut b := new_chunk_builder(sh)
	mut put := []Node{}
	for i in 0 .. 100 {
		v := if i == 60 {
			mk_string('sixty')
		} else if i == 70 {
			mk_map([mk_entry('n', mk_int(70))])
		} else if i == 80 {
			mk_element(Element{
				name: 'err'
			})
		} else if i % 9 == 0 {
			mk_null()
		} else {
			mk_int(i64(i))
		}
		put << v
		assert b.push([v, mk_int(1)])
	}
	ch := b.seal()
	assert ch.col(0).kind() == .dense_union
	assert ch.col(1).kind() == .integer
	for i in 0 .. 100 {
		same_node(ch.cell(i, 0) or { panic('absent') }, put[i])
	}
	// The record holding the err carries the contains-err bit, as the map would.
	r := ch.record(80)
	assert r.has_err()
	same_node(r, mk_map([mk_entry('v', put[80]), mk_entry('w', mk_int(1))]))
}

fn test_nulls_before_the_first_value_and_an_all_null_column() {
	sh := col_shape(['x', 'y'])
	mut b := new_chunk_builder(sh)
	assert b.push([mk_null(), mk_null()])
	assert b.push([mk_null(), mk_null()])
	assert b.push([mk_float(1.5), mk_null()])
	ch := b.seal()
	assert ch.col(0).kind() == .float64
	assert ch.col(1).kind() == .null_col
	same_node(ch.cell(0, 0) or { panic('absent') }, mk_null())
	same_node(ch.cell(2, 0) or { panic('absent') }, mk_float(1.5))
	same_node(ch.cell(1, 1) or { panic('absent') }, mk_null())
}

fn test_an_absent_key_is_not_a_null() {
	sh := col_shape(['p', 'q', 'r'])
	mut b := new_chunk_builder(sh)
	assert b.push([mk_int(1), mk_string('a'), mk_null()])
	assert b.push_present([mk_int(2), mk_null(), mk_null()], [true, false, true])
	ch := b.seal()
	assert ch.col(1).absent_count() == 1
	assert ch.col(2).null_count() == 2
	if _ := ch.cell(1, 1) {
		assert false, 'an absent key read as present'
	}
	r := ch.record(1)
	assert !r.map_has('q')
	assert r.map_has('r')
	same_node(r, mk_map([mk_entry('p', mk_int(2)), mk_entry('r', mk_null())]))
	same_node(ch.record(0), mk_shaped_map(sh, [mk_int(1), mk_string('a'),
		mk_null()]))
}

fn test_a_chunk_holds_at_most_chunk_rows_max_records() {
	sh := col_shape(['i', 'j'])
	mut b := new_chunk_builder(sh)
	for i in 0 .. chunk_rows_max {
		assert b.push([mk_int(i64(i)), mk_int(-i64(i))])
	}
	assert b.is_full()
	assert !b.push([mk_int(0), mk_int(0)])
	assert !b.push([mk_int(0)]) // wrong arity
	ch := b.seal()
	assert ch.rows == chunk_rows_max
	assert ch.col(0).width() == 4
	last := ch.cell(chunk_rows_max - 1, 1) or { panic('absent') }
	assert last.int_value() == -i64(chunk_rows_max - 1)
}

fn rec(i int) Node {
	return mk_shaped_map(col_shape(['id', 'g', 'v']), [mk_int(i64(i)),
		mk_string('g${i % 10}'), mk_float(f64(i) * 0.5)])
}

fn test_a_list_seals_chunks_of_chunk_rows_max_and_reads_every_record() {
	sh := col_shape(['id', 'g', 'v'])
	n := 2 * chunk_rows_max + 1000
	mut b := new_record_list_builder()
	for i in 0 .. n {
		assert b.push_record(mk_shaped_map(sh, [mk_int(i64(i)),
			mk_string('g${i % 10}'), mk_float(f64(i) * 0.5)]))
	}
	l := b.finish()
	assert l.len() == n
	assert l.chunks.len == 3
	assert l.chunks[0].rows == chunk_rows_max
	assert l.chunks[2].rows == 1000
	for i in [0, 1, chunk_rows_max - 1, chunk_rows_max, chunk_rows_max + 1, n - 1] {
		same_node(l.record(i), rec(i))
	}
	// 3 columns of 65,536 rows: i32 ids, one-byte dictionary indices, f64: about 13 B a record.
	assert l.chunks[0].buffer_bytes() < 14 * chunk_rows_max
}

// A string column keeps one dictionary for the whole list, as pandas' categoricals do: H2O's id3
// (1e5 distinct of 1e7 rows) costs 4 B a row, not its 16 B of offsets and bytes. A column of
// unique strings leaves the dictionary at the first seal and stays plain.
fn test_the_dictionary_is_the_lists_and_unique_strings_stay_plain() {
	sh := col_shape(['k', 'u'])
	n := 3 * chunk_rows_max + 7
	distinct := 50000
	mut b := new_record_list_builder()
	for i in 0 .. n {
		assert b.push_record(mk_shaped_map(sh, [
			mk_string('id${(i * 7919) % distinct:010}'),
			mk_string('unique-${i}'),
		]))
	}
	l := b.finish()
	assert l.chunks.len == 4
	mut seen := 0
	for ch in l.chunks {
		// one dictionary, read by each chunk as it stood at the seal: its length only grows
		assert ch.col(0).kind() == .dict
		assert ch.col(0).width() <= 2
		d := ch.col(0).dictionary() or { panic('no dictionary') }
		assert d.len() >= seen && d.len() <= distinct
		seen = d.len()
		assert ch.col(1).kind() == .utf8
	}
	last := l.chunks[3].col(0).dictionary() or { panic('no dictionary') }
	assert last.len() == distinct
	for i in [0, 1, chunk_rows_max - 1, chunk_rows_max, 2 * chunk_rows_max + 5, n - 1] {
		same_node(l.record(i), mk_shaped_map(sh, [
			mk_string('id${(i * 7919) % distinct:010}'),
			mk_string('unique-${i}'),
		]))
	}
	// The second list's dictionary is its own.
	mut b2 := new_record_list_builder()
	for i in 0 .. 100 {
		assert b2.push_record(mk_shaped_map(sh, [mk_string('x'),
			mk_string('y${i}')]))
	}
	l2 := b2.finish()
	d2 := l2.chunks[0].col(0).dictionary() or { panic('no dictionary') }
	assert d2.len() == 1
}

// §4.4 (cx-core-code#168): byte ranges loaded by separate builders read separate dictionaries;
// dict_union makes one whose first entries are the first range's, and column_over_dict re-indexes
// another range's column into it — the same records, null rows kept, every chunk on one dictionary.
fn test_ranges_dictionaries_unite_in_range_order_and_reindex_to_the_same_records() {
	sh := col_shape(['k', 'n'])
	vals1 := ['a', 'b', 'c']
	vals2 := ['c', 'd', 'a']
	mut b1 := new_record_list_builder()
	mut b2 := new_record_list_builder()
	for i in 0 .. 300 {
		assert b1.push_record(mk_shaped_map(sh, [mk_string(vals1[i % 3]), mk_int(i)]))
		v2 := if i % 7 == 4 { mk_null() } else { mk_string(vals2[i % 3]) }
		assert b2.push_record(mk_shaped_map(sh, [v2, mk_int(i)]))
	}
	l1 := b1.finish()
	l2 := b2.finish()
	c1 := l1.chunks[0].col(0)
	c2 := l2.chunks[0].col(0)
	assert c1.kind() == .dict && c2.kind() == .dict
	d1 := c1.dictionary() or { panic('no dictionary') }
	d2 := c2.dictionary() or { panic('no dictionary') }
	u, maps := dict_union([d1, d2])
	assert u.len() == 4
	assert [u.text_at(0), u.text_at(1), u.text_at(2), u.text_at(3)] == ['a', 'b', 'c', 'd']
	assert maps == [[0, 1, 2], [2, 3, 0]]
	// the first range's chunks read the union as they are; the second's are re-indexed
	assert dict_prefix_of(d1, u)
	assert !dict_prefix_of(d2, u)
	r2 := column_over_dict(c2, u, maps[1]) or { panic('not re-indexed') }
	du := r2.dictionary() or { panic('no dictionary') }
	assert voidptr(du) == voidptr(u)
	l3 := list_of_chunks([
		chunk_over(['k', 'n'], [r2, l2.chunks[0].col(1)], c2.len()) or { panic('no chunk') },
	])
	for i in 0 .. 300 {
		assert r2.is_valid(i) == c2.is_valid(i)
		same_node(l3.record(i), l2.record(i))
	}
	_ := column_over_dict(c1, u, maps[0]) or { panic('the first range does not re-index') }
	// a plain string column has no dictionary to re-index (a full chunk of unique strings: the
	// seal's cost rule is judged on a full chunk)
	mut b4 := new_record_list_builder()
	for i in 0 .. chunk_rows_max {
		assert b4.push_record(mk_shaped_map(sh, [mk_string('unique-${i}'), mk_int(i)]))
	}
	c4 := b4.finish().chunks[0].col(0)
	assert c4.kind() == .utf8
	if _ := column_over_dict(c4, u, maps[0]) {
		assert false, 'a plain string column was re-indexed'
	}
}

// cx-core-code#168's load keeps a piece's text field and drains the builder for the next piece:
// column_sealed copies an open chunk's column (pieces()) so it reads the same rows after the
// builder's buffers take the next piece; a sealed column is answered as it is.
fn test_a_sealed_piece_column_outlives_the_drain() {
	sh := col_shape(['k', 'n'])
	mut b := new_record_list_builder()
	for i in 0 .. 100 {
		assert b.push_record(mk_shaped_map(sh, [mk_string('a${i % 4}'), mk_int(i)]))
	}
	chs := b.pieces() or { panic('no pieces') }
	assert chs.len == 1
	open := chs[0].col(0)
	kept := column_sealed(open)
	assert voidptr(column_sealed(kept)) == voidptr(kept)
	b.drain(max_int)
	for i in 0 .. 100 {
		assert b.push_record(mk_shaped_map(sh, [mk_string('b${i % 7}'), mk_int(-i)]))
	}
	l := list_of_chunks([chunk_over(['k', 'n'], [kept, column_of_ints([]i64{len: 100, init: index})],
		100) or { panic('no chunk') }])
	for i in 0 .. 100 {
		same_node(l.record(i), mk_shaped_map(sh, [mk_string('a${i % 4}'), mk_int(i)]))
	}
}

fn test_a_new_key_widens_the_shape_and_earlier_records_read_it_absent() {
	mut b := new_record_list_builder()
	r0 := mk_map([mk_entry('a', mk_int(1)), mk_entry('b', mk_int(2))])
	r1 := mk_map([mk_entry('a', mk_int(3)), mk_entry('b', mk_int(4)),
		mk_entry('c', mk_string('new'))])
	r2 := mk_map([mk_entry('a', mk_int(5))])
	r3 := mk_map([mk_entry('b', mk_int(6)), mk_entry('c', mk_string('x'))])
	for r in [r0, r1, r2, r3] {
		assert b.push_record(r)
	}
	l := b.finish()
	assert l.chunks.len == 1
	assert l.chunks[0].col_count() == 3
	same_node(l.record(0), r0)
	same_node(l.record(1), r1)
	same_node(l.record(2), r2)
	same_node(l.record(3), r3)
	assert !l.record(0).map_has('c')
}

fn test_keys_in_another_order_start_a_chunk_of_their_own() {
	mut b := new_record_list_builder()
	r0 := mk_map([mk_entry('a', mk_int(1)), mk_entry('b', mk_int(2))])
	r1 := mk_map([mk_entry('b', mk_int(3)), mk_entry('a', mk_int(4))])
	r2 := mk_map([mk_entry('b', mk_int(5)), mk_entry('a', mk_int(6))])
	for r in [r0, r1, r2] {
		assert b.push_record(r)
	}
	l := b.finish()
	assert l.chunks.len == 2
	same_node(l.record(0), r0)
	same_node(l.record(1), r1)
	same_node(l.record(2), r2)
}

fn test_a_list_that_is_not_records_is_refused() {
	mut b := new_record_list_builder()
	assert b.push_record(mk_map([mk_entry('a', mk_int(1))]))
	assert !b.push_record(mk_int(1))
	assert !b.push_record(mk_map([mk_entry('a', mk_int(1)), mk_entry('a', mk_int(2))]))
	if _ := shaped_record_list_of([mk_map([mk_entry('a', mk_int(1))]),
		mk_string('x')])
	{
		assert false, 'a list with a non-record became a shaped record list'
	}
}

fn test_a_cell_update_copies_one_column_and_shares_the_rest() {
	sh := col_shape(['a', 'b', 'c'])
	mut b := new_chunk_builder(sh)
	for i in 0 .. 100 {
		assert b.push([mk_int(i64(i)), mk_string('s${i}'), mk_bool(i % 2 == 0)])
	}
	ch := b.seal()
	ch2 := ch.with_cell(5, 1, mk_string('changed'), true)
	assert voidptr(ch2.col(0)) == voidptr(ch.col(0))
	assert voidptr(ch2.col(2)) == voidptr(ch.col(2))
	assert voidptr(ch2.col(1)) != voidptr(ch.col(1))
	same_node(ch.cell(5, 1) or { panic('absent') }, mk_string('s5'))
	same_node(ch2.cell(5, 1) or { panic('absent') }, mk_string('changed'))
	same_node(ch2.cell(6, 1) or { panic('absent') }, mk_string('s6'))
	ch3 := ch.with_cell(7, 2, mk_null(), false)
	if _ := ch3.cell(7, 2) {
		assert false, 'the removed key still reads present'
	}
}

fn test_the_list_value_reads_as_its_records_everywhere() {
	sh := col_shape(['id', 'g', 'v'])
	mut items := []Node{}
	for i in 0 .. 500 {
		items << mk_shaped_map(sh, [mk_int(i64(i)), mk_string('g${i % 10}'),
			mk_float(f64(i) * 0.5)])
	}
	l := shaped_record_list_of(items) or { panic('not a record list') }
	v := mk_shaped_record_list('__cx_arr__', l)
	plain := mk_element(Element{
		name:  '__cx_arr__'
		items: items
	})
	got := v.shaped_record_list() or { panic('the value lost its list') }
	assert voidptr(got) == voidptr(l)
	assert v.element_head().items.len == 0
	same_node(v, plain)
	// The twin is built once and kept.
	assert voidptr(v.element()) == voidptr(v.element())
	assert v.element().items.len == 500
	if _ := plain.shaped_record_list() {
		assert false, 'a plain list answered a shaped record list'
	}
	// A copy of the element with other items reads its own items, not the list.
	cp := mk_element(Element{
		...*v.element_head()
		items: [mk_int(1)]
	})
	if _ := cp.shaped_record_list() {
		assert false, 'a copy read a list that is not its own'
	}
	assert cp.element().items.len == 1
}

fn test_items_that_are_not_records_keep_their_place() {
	mut b := new_record_list_builder()
	e := mk_element(Element{
		name: 'err'
	})
	mut put := []Node{}
	for i in 0 .. 10 {
		put << if i == 3 || i == 4 || i == 9 { e } else { mk_map([
				mk_entry('a', mk_int(i64(i))),
			]) }
	}
	for v in put {
		b.push_item(v)
	}
	assert !b.records_only()
	l := b.finish()
	assert l.len() == 10
	assert l.chunks.len == 4 // records 0-2, errs 3-4, records 5-8, err 9
	assert !l.chunks[1].is_records()
	assert (l.flags & node_flag_has_err) != 0
	for i, v in put {
		same_node(l.record(i), v)
	}
	vals := l.records()
	assert vals.len == 10
	same_node(mk_shaped_record_list('__cx_seq__', l), mk_element(Element{
		name:  '__cx_seq__'
		items: put
	}))
}

// A reader's row pushed as text in place (push_text_row) is the record push_record makes of the
// same cells as strings (cx-core-data#77).
fn test_a_text_row_is_the_record_of_its_strings() {
	sh := col_shape(['id1', 'v1', 'u'])
	n := chunk_rows_max + 100
	mut a := new_record_list_builder()
	mut b := new_record_list_builder()
	for i in 0 .. n {
		cells := ['id${i % 7:03}', '${i % 5}', 'u-${i}']
		a.push_text_row(sh, cells.map(it.str), cells.map(it.len))
		assert b.push_record(mk_shaped_map(sh, cells.map(mk_string(it))))
	}
	la := a.finish()
	lb := b.finish()
	assert la.len() == n && lb.len() == n
	assert la.chunks.len == lb.chunks.len
	for j, ch in la.chunks {
		for k in 0 .. ch.col_count() {
			assert ch.col(k).kind() == lb.chunks[j].col(k).kind()
		}
	}
	for i in [0, 1, 99, chunk_rows_max - 1, chunk_rows_max, n - 1] {
		same_node(la.record(i), lb.record(i))
	}
}

// present_at and valid_at read the two notions of a missing cell (D1 (a)) from the bitmaps: a
// record without the key is not present, a present null is not valid (cx-core-code#168).
fn test_present_and_valid_read_absent_and_null_cells() {
	sh := col_shape(['a', 'b'])
	mut b := new_record_list_builder()
	b.push_record(mk_shaped_map(sh, [mk_int(1), mk_null()]))
	b.push_record(mk_map([MapEntry{
		key_type:  .string_type
		key_value: sv_string('a')
		value:     mk_int(2)
	}]))
	b.push_record(mk_shaped_map(sh, [mk_int(3), mk_string('x')]))
	l := b.finish()
	ch := l.chunks[0]
	bc := ch.col(1)
	assert [bc.present_at(0), bc.present_at(1), bc.present_at(2)] == [true, false, true]
	assert bc.valid_at(0) == false && bc.valid_at(2) == true
	ac := ch.col(0)
	assert ac.present_at(1) && ac.valid_at(1)
	// a column of nulls only: present, never valid
	mut b2 := new_record_list_builder()
	sh2 := col_shape(['n', 'x'])
	b2.push_record(mk_shaped_map(sh2, [mk_null(), mk_int(1)]))
	b2.push_record(mk_shaped_map(sh2, [mk_null(), mk_int(2)]))
	nc := b2.finish().chunks[0].col(0)
	assert nc.present_at(0) && !nc.valid_at(0) && !nc.valid_at(1)
}

// cx-platform-store#30: reading a shaped record list's list or head name builds no twin; the first
// reader of its items through element() builds the records as maps, and the list says so.
fn test_the_twin_is_built_only_by_a_reader_of_the_items() {
	sh := col_shape(['id', 'v'])
	mut items := []Node{}
	for i in 0 .. 50 {
		items << mk_shaped_map(sh, [mk_int(i64(i)), mk_float(f64(i) * 0.5)])
	}
	l := shaped_record_list_of(items) or { panic('not a record list') }
	v := mk_shaped_record_list('__cx_seq__', l)
	_ := v.shaped_record_list() or { panic('the value lost its list') }
	assert v.element_head().name == '__cx_seq__'
	assert !v.shaped_list_twin_built()
	assert v.element().items.len == 50
	assert v.shaped_list_twin_built()
	assert !mk_int(3).shaped_list_twin_built()
}

// A load that parses its other fields builds only its text fields' columns (columnar.md §4.4):
// TextColumns builds each one as a builder builds a record's string field — a dictionary carried
// from piece to piece by drain, a sealed piece that outlives the drain, and plain strings from the
// next piece on once the dictionary passes drain's bound.
fn test_text_columns_carry_a_dictionary_across_pieces_and_seal_each_piece() {
	mut t := new_text_columns(2)
	mut sealed := []&Column{}
	mut dict0 := unsafe { &Column(nil) }
	for piece in [['a', 'b', 'a'], ['c', 'a'], ['b']] {
		for s in piece {
			t.push(0, s.str, s.len)
			u := 'u-${s}-${sealed.len}'
			t.push(1, u.str, u.len)
		}
		k := t.sealed(0)
		assert k.kind() == .dict
		d := k.dictionary() or { panic('no dictionary') }
		if isnil(dict0) {
			dict0 = d
		}
		// one dictionary that only grows: every piece's is a prefix of the last
		assert d.text_at(0) == 'a'
		sealed << k
		sealed << t.sealed(1)
		t.drain(16)
	}
	assert sealed[4].dictionary() or { panic('none') }.len() == 3
	want := [['a', 'b', 'a'], ['c', 'a'], ['b']]
	for p, w in want {
		k := sealed[2 * p]
		u := sealed[2 * p + 1]
		assert k.len() == w.len && u.len() == w.len
		for i, s in w {
			assert tc_text(k, i) == s
			assert tc_text(u, i) == 'u-${s}-${2 * p}'
		}
	}
	// past drain's bound the column drops its dictionary and reads plain strings
	t.push(0, 'x'.str, 1)
	t.drain(0)
	t.push(0, 'y'.str, 1)
	y := t.sealed(0)
	assert y.kind() == .utf8 && y.len() == 1 && y.text_at(0) == 'y'
}

// cx-core-data#83 row 4 (csv.md §3.1 rows-with-schema): a reader's :date field is built as a text
// column of that ascription from its ISO text in place — every row reads back as the date value a
// builder of date values would hold, across pieces and past drain's dictionary bound; a string
// column beside it stays a string column.
fn test_text_columns_push_as_keeps_a_date_ascription_across_pieces() {
	mut t := new_text_columns(2)
	mut sealed := []&Column{}
	want := [['2021-09-22', '2023-11-11', '2021-09-22'], ['2024-02-03'], ['2023-11-11', '2020-02-29']]
	for pi, piece in want {
		for s in piece {
			t.push_as(0, .date_type, s.str, s.len)
			t.push(1, s.str, s.len)
		}
		sealed << t.sealed(0)
		sealed << t.sealed(1)
		t.drain(if pi == 1 { 0 } else { 16 })
	}
	for p, w in want {
		d := sealed[2 * p]
		s := sealed[2 * p + 1]
		assert d.scalar_type() == .date_type
		assert s.scalar_type() == .string_type
		assert d.len() == w.len && s.len() == w.len
		for i, x in w {
			assert tc_text(d, i) == x
			assert tc_text(s, i) == x
		}
	}
	// A shape holds two keys or more (mk_map_shape): the date column is read back beside its
	// string twin, as the record a builder of the same values seals.
	mut b := new_chunk_builder(col_shape(['d', 's']))
	for x in want[0] {
		assert b.push([mk_scalar(.date_type, sv_string(x)), mk_string(x)])
	}
	got := chunk_over(['d', 's'], [sealed[0], sealed[1]], want[0].len) or { panic('chunk') }
	built := b.seal()
	for i in 0 .. want[0].len {
		for j in 0 .. 2 {
			same_node(got.cell(i, j) or { panic('absent') }, built.cell(i, j) or { panic('absent') })
		}
	}
}

// tc_text is row i of a string column, a dictionary's or plain.
fn tc_text(c &Column, i int) string {
	if c.kind() == .dict {
		d := c.dictionary() or { panic('no dictionary') }
		return d.text_at(c.dict_index(i))
	}
	return c.text_at(i)
}

// cx-private#2047 (LEVER 3, TPC-H q13/q22): a load that keeps ONE field — [yield {c_custkey: [cast
// $r.c_custkey :int]}] — is a chunk of one column. Its records are shaped maps of a one-key shape
// (mk_map_shape keeps its two-key floor for the readers; a chunk's shape is the chunk's own), each
// the map {k: v}; a sealed copy keeps that shape. A chunk of no field, or one name twice, is none.
fn test_a_one_field_chunk_reads_one_key_records() {
	n := 4
	ch := chunk_over(['k'], [column_of_ints([i64(5), 6, 7, 8])], n) or { panic('one-field chunk') }
	assert !isnil(ch.root.shape)
	assert ch.root.shape.keys.len == 1
	l := list_of_chunks([ch])
	assert l.len() == n
	for i in 0 .. n {
		r := l.record(i)
		assert r.map_is_shaped()
		assert r.map_len() == 1
		same_node(r, mk_map([mk_entry('k', mk_int(i64(i + 5)))]))
		v := r.map_get('k') or { panic('k') }
		same_node(v, mk_int(i64(i + 5)))
	}
	sc := ch.root.sealed_copy()
	assert !isnil(sc.shape)
	assert sc.shape.keys.len == 1
	if _ := chunk_over([]string{}, []&Column{}, 0) {
		assert false, 'a chunk of no field'
	}
	if _ := mk_map_shape_strings(['k']) {
		assert false, 'mk_map_shape keeps its two-key floor'
	}
}

// cx-core-code#164 (design D1 (a); columnar.md §6.1): a column every row reads absent makes the
// chunk's records lack its key — a record is the map of its present keys — so a list of chunks with
// and without the key's values reads as the records a builder of those maps would hold. A left
// join's unmatched rows are such a chunk (their right fields absent).
fn test_an_absent_column_leaves_its_key_out_of_every_record() {
	n := 3
	c1 := chunk_over(['a', 'b'], [column_of_ints([i64(1), 2, 3]), column_of_floats([0.5, 1.5,
		2.5])], n) or { panic('chunk 1') }
	c2 := chunk_over(['a', 'b'], [column_of_ints([i64(7), 8, 9]), column_absent(n)], n) or {
		panic('chunk 2')
	}
	ab := c2.col(1)
	assert ab.len() == n
	assert ab.absent_count() == n
	for i in 0 .. n {
		assert !ab.present_at(i)
	}
	l := list_of_chunks([c1, c2])
	assert l.len() == 2 * n
	for i in 0 .. n {
		same_node(l.record(i), mk_shaped_map(col_shape(['a', 'b']), [mk_int(i64(i + 1)),
			mk_float(f64(i) + 0.5)]))
		r := l.record(n + i)
		assert r.map_len() == 1
		same_node(r, mk_map([mk_entry('a', mk_int(i64(i + 7)))]))
	}
	assert column_absent(0).len() == 0
}

// cx-core-code#164 (columnar.md §6.1): a join gathers its matches' fields in no order — every cell at
// its row, whatever chunk each row lies in and however often the rows change chunks, whatever the
// chunks' sizes (a reader's chunks of chunk_rows_max, a range's short last chunk, an empty chunk).
fn test_a_gather_in_no_order_reads_every_cell_where_it_lies() {
	sh := col_shape(['id', 'g', 'u', 'v'])
	n := 2 * chunk_rows_max + 1000
	mut b := new_record_list_builder()
	for i in 0 .. n {
		assert b.push_record(mk_shaped_map(sh, [mk_int(i64(i) * 3 - 7), mk_string('g${i % 10}'),
			mk_string('u${i}'), mk_float(f64(i) * 0.5)]))
	}
	l := b.finish()
	assert l.chunks.len == 3
	mut rows := []int{cap: 4096}
	for i in 0 .. 4096 {
		rows << (i * 7919 + 13) % n
	}
	rows << n - 1
	rows << 0
	for f, name in ['id', 'g', 'u', 'v'] {
		g := l.gather_field(f, rows) or { panic('no gather of ${name}') }
		assert g.len() == rows.len
		if name == 'g' {
			assert g.kind() == .dict
		}
		for i, r in rows {
			want := l.record(r).map_get(name) or { panic('no ${name}') }
			same_node(g.cell(i), want)
		}
	}
	// chunks of 3, 2, 0 and 3 records, and of 3, 3 and 2: every row's chunk found, empty ones passed
	mk := fn (lo int, m int) &Chunk {
		mut ids := []i64{}
		mut vs := []f64{}
		for i in lo .. lo + m {
			ids << i64(i)
			vs << f64(i) + 0.25
		}
		return chunk_over(['a', 'b'], [column_of_ints(ids), column_of_floats(vs)], m) or {
			panic('chunk')
		}
	}
	uneven := list_of_chunks([mk(0, 3), mk(3, 2), mk(5, 0), mk(5, 3)])
	even := list_of_chunks([mk(0, 3), mk(3, 3), mk(6, 2)])
	for l2 in [uneven, even] {
		mut cur := l2.indexed_cursor(8)
		for r in 0 .. 8 {
			ch, j := cur.at(r)
			same_node(ch.record(j), l2.record(r))
		}
		order := [7, 0, 4, 3, 6, 1, 5, 2]
		ga := l2.gather_field(0, order) or { panic('no gather a') }
		gb := l2.gather_field(1, order) or { panic('no gather b') }
		for i, r in order {
			same_node(ga.cell(i), mk_int(i64(r)))
			same_node(gb.cell(i), mk_float(f64(r) + 0.25))
		}
	}
}

// cx-core-code#164 (columnar.md §6.1; the integer column of columns.v: values at the narrowest
// width that holds them): a gather over runs of consecutive rows — a join's left side, read in
// order — reads every cell where it lies across chunks of different integer widths, and its integer
// column is held at the narrowest width that holds the gathered values, not at its chunks' widest.
fn test_a_gather_of_runs_across_chunks_keeps_every_cell_and_the_narrowest_width() {
	ints := [[i64(0), 1, 2, 3, 4, 5, 6, 7], [i64(1000), -1001, 1002, 1003, 1004],
		[i64(5), 6, 10000000000, -7, 8, 9]]
	mut chunks := []&Chunk{}
	for v in ints {
		mut fs := []f64{}
		for x in v {
			fs << f64(x) + 0.5
		}
		chunks << chunk_over(['a', 'f'], [column_of_ints(v), column_of_floats(fs)], v.len) or {
			panic('chunk')
		}
	}
	l := list_of_chunks(chunks)
	assert l.chunks[0].col(0).width() == 1
	assert l.chunks[1].col(0).width() == 2
	assert l.chunks[2].col(0).width() == 8
	// every row in order (runs that cross both chunk ends); a run inside the widest chunk whose
	// values fit one byte; runs and single rows mixed, in and out of order; one row
	cases := [[]int{len: 19, init: index}, [13, 14], [15, 16, 17, 18], [2, 3, 4, 9, 10, 11, 0, 18,
		17, 13, 14], [7, 8], [12]]
	for rows in cases {
		for f, name in ['a', 'f'] {
			g := l.gather_field(f, rows) or { panic('no gather of ${name}') }
			assert g.len() == rows.len
			for i, r in rows {
				want := l.record(r).map_get(name) or { panic('no ${name}') }
				same_node(g.cell(i), want)
			}
			if name == 'a' {
				mut glo := i64(0)
				mut ghi := i64(0)
				for r in rows {
					x := (l.record(r).map_get('a') or { panic('a') }).int_value()
					glo = if x < glo { x } else { glo }
					ghi = if x > ghi { x } else { ghi }
				}
				want_w := if glo >= -128 && ghi <= 127 {
					1
				} else if glo >= -32768 && ghi <= 32767 {
					2
				} else if glo >= -2147483648 && ghi <= 2147483647 {
					4
				} else {
					8
				}
				assert g.width() == want_w, 'rows ${rows}: width ${g.width()}, the narrowest ${want_w}'
			}
		}
	}
	// a reader's chunks (a dictionary column among them): a run across a chunk end, every field
	sh := col_shape(['id', 'g', 'u', 'v'])
	n := 2 * chunk_rows_max + 10
	mut b := new_record_list_builder()
	for i in 0 .. n {
		assert b.push_record(mk_shaped_map(sh, [mk_int(i64(i) * 3 - 7), mk_string('g${i % 10}'),
			mk_string('u${i}'), mk_float(f64(i) * 0.5)]))
	}
	l2 := b.finish()
	assert l2.chunks.len == 3
	run := []int{len: 1000, init: chunk_rows_max - 500 + index}
	for f, name in ['id', 'g', 'u', 'v'] {
		g := l2.gather_field(f, run) or { panic('no gather of ${name}') }
		if name == 'g' {
			assert g.kind() == .dict
		}
		for i, r in run {
			want := l2.record(r).map_get(name) or { panic('no ${name}') }
			same_node(g.cell(i), want)
		}
	}
}

// columnar.md §5.4 (cx-core-code#164): a join's gathers answer, at each of its rows in that order,
// the cell its record reads — through one cursor over the list shared by every gather of a join, as
// through a cursor of the gather's own. Rows in order with gaps (a join's left side), rows in no
// order with repeats (its right side), a run across each chunk end, every kind a gather writes
// (integers at three widths, a float, a dictionary, plain text, a column with nulls).
fn test_a_gather_through_a_shared_cursor_answers_every_cell_of_rows_in_any_order() {
	sh := col_shape(['id', 'small', 'g', 'u', 'v', 'n'])
	n := 3 * chunk_rows_max + 17
	mut b := new_record_list_builder()
	for i in 0 .. n {
		nv := if i % 7 == 3 { mk_null() } else { mk_int(i64(i % 1000)) }
		assert b.push_record(mk_shaped_map(sh, [mk_int(i64(i) * 40000 - 7), mk_int(i64(i % 100)),
			mk_string('g${i % 10}'), mk_string('u${i}'), mk_float(f64(i) * 0.5), nv]))
	}
	l := b.finish()
	assert l.chunks.len == 4
	other := list_of_chunks([l.chunks[0]])
	mut left := []int{}
	for i in 0 .. n {
		if i % 10 != 4 {
			left << i
		}
	}
	mut right := []int{}
	mut x := u64(12345)
	for _ in 0 .. chunk_rows_max {
		x = x * 6364136223846793005 + 1442695040888963407
		right << int((x >> 33) % u64(n))
	}
	across := []int{len: n - chunk_rows_max / 2, init: chunk_rows_max / 2 + index}
	cur := l.indexed_cursor(chunk_rows_max)
	foreign := other.indexed_cursor(chunk_rows_max)
	for rows_all in [left, right, across] {
		mut lo := 0
		for lo < rows_all.len {
			hi := if lo + chunk_rows_max < rows_all.len { lo + chunk_rows_max } else { rows_all.len }
			rows := rows_all[lo..hi]
			for f, name in ['id', 'small', 'g', 'u', 'v', 'n'] {
				own := l.gather_field(f, rows) or { panic('no gather of ${name}') }
				for c in [cur, foreign] {
					g := l.gather_field_by(f, rows, c) or { panic('no shared gather of ${name}') }
					assert g.len() == rows.len
					assert g.kind() == own.kind()
					assert g.width() == own.width(), '${name}: width ${g.width()} vs ${own.width()}'
					for i, r in rows {
						want := l.record(r).map_get(name) or { panic('no ${name}') }
						same_node(g.cell(i), want)
					}
				}
			}
			lo = hi
		}
	}
}

// columnar.md §4.1: a new buffer reads zero in every byte, its padding included, until it is written
// — also where the allocator hands back memory a dropped buffer filled (cx-core-code#164: the buffer
// is zeroed once, by the allocator's zero fill).
fn test_a_new_buffer_reads_zero_in_every_byte_after_a_dropped_one_was_filled() {
	for size in [1, 63, 64, 100, 4096, 40000, 1 << 20, (8 << 20) + 5] {
		for _ in 0 .. 4 {
			mut junk := colbuf_alloc(size)
			unsafe { vmemset(junk.p, 0xab, junk.cap) }
			junk = ColBuf{}
			gc_collect()
			b := colbuf_alloc(size)
			assert b.cap >= size && b.cap % 64 == 0 && u64(b.p) % 64 == 0
			for i in 0 .. b.cap {
				assert unsafe { b.p[i] } == 0, 'byte ${i} of a ${size}-byte buffer reads ${unsafe { b.p[i] }}'
			}
		}
	}
}

// columnar.md §5.4 (cx-core-code#164): a gather answers the cell each of its rows' records reads,
// in the rows' order — rows in no order, rows in runs, repeated rows, rows on both sides of an
// empty chunk — whatever cursor the gather is handed: one with a table (indexed_cursor), one that
// searches (cursor), one over a one-chunk list; for every kind whose cells are copied as words
// (integers whose chunks agree on one width or not, floats, a dictionary) and for plain text.
fn test_a_gather_through_any_cursor_answers_each_rows_cell_over_empty_and_uneven_chunks() {
	// the text columns are gathered from one list, so every chunk reads its dictionary (`g`)
	sh := col_shape(['a', 'f', 'g', 'u'])
	mut sb := new_record_list_builder()
	for i in 0 .. 95 {
		assert sb.push_record(mk_shaped_map(sh, [mk_int(i64(i)), mk_float(f64(i)), mk_string('g${i % 3}'),
			mk_string('u${i}-${'x'.repeat(i % 5)}')]))
	}
	src := sb.finish()
	mk := fn [src] (lo int, m int, big bool) &Chunk {
		mut ids := []i64{}
		mut vs := []f64{}
		for i in lo .. lo + m {
			ids << if big { i64(i) * 100000 } else { i64(i) }
			vs << f64(i) + 0.25
		}
		rows := []int{len: m, init: lo + index}
		g := src.gather_field(2, rows) or { panic('g') }
		u := src.gather_field(3, rows) or { panic('u') }
		return chunk_over(['a', 'f', 'g', 'u'], [column_of_ints(ids), column_of_floats(vs), g, u],
			m) or { panic('chunk') }
	}
	one_width := list_of_chunks([mk(0, 40, false), mk(40, 0, false), mk(40, 25, false), mk(65, 0, false), mk(65, 30, false)])
	two_widths := list_of_chunks([mk(0, 40, false), mk(40, 0, false), mk(40, 25, true), mk(65, 30, false)])
	single := list_of_chunks([mk(0, 95, false)])
	assert one_width.chunks[0].col(0).width() == one_width.chunks[4].col(0).width()
	assert two_widths.chunks[0].col(0).width() != two_widths.chunks[2].col(0).width()
	mut scattered := []int{}
	mut x := u64(7)
	for _ in 0 .. 300 {
		x = x * 6364136223846793005 + 1442695040888963407
		scattered << int((x >> 33) % 95)
	}
	in_order := []int{len: 95, init: index}
	mixed := [94, 0, 39, 40, 41, 64, 65, 66, 1, 2, 3, 64, 64, 94, 93, 92, 40]
	for l in [one_width, two_widths, single] {
		for rows in [scattered, in_order, mixed, [17], []int{}] {
			for f, name in ['a', 'f', 'g', 'u'] {
				for c in [l.indexed_cursor(rows.len), l.cursor()] {
					g := l.gather_field_by(f, rows, c) or { panic('no gather of ${name}') }
					assert g.len() == rows.len
					for i, r in rows {
						want := l.record(r).map_get(name) or { panic('no ${name}') }
						same_node(g.cell(i), want)
					}
				}
			}
		}
	}
}

// cx-core-code#165 (table.md §3.2; columnar.md §4.1): a column of `n` rows that each read one string
// — an unpivot's name column, written once per chunk with no string per row — reads that string at
// every row, as a chunk's field and through a gather, for a plain, an empty and a non-ASCII string,
// and holds no row when `n` is 0.
fn test_a_repeated_text_column_reads_its_string_at_every_row() {
	for s in ['price', '', 'é名 x'] {
		for n in [0, 1, 300] {
			c := column_of_text_repeated(s, n)
			assert c.len() == n
			if n == 0 {
				continue
			}
			ch := chunk_over(['k', 'variable'], [column_of_ints([]i64{len: n, init: i64(index)}),
				c], n) or { panic('chunk') }
			l := list_of_chunks([ch, ch])
			assert l.len() == 2 * n
			for i in [0, n / 2, n - 1, n, 2 * n - 1] {
				same_node(l.record(i), mk_shaped_map(col_shape(['k', 'variable']), [
					mk_int(i64(i % n)),
					mk_string(s),
				]))
			}
			g := l.gather_field(1, [2 * n - 1, 0, n]) or { panic('gather') }
			assert g.len() == 3
			for i in 0 .. 3 {
				same_node(g.cell(i), mk_string(s))
			}
		}
	}
}

// cx-core-code#165 (design D1 (a); table.md §3.1): a column whose rows are marked not present reads
// absent there — the record lacks the key, the other rows read their values — for an int and a float
// column, as a chunk's field and through a gather; every row present answers the column itself.
fn test_a_column_with_absent_rows_leaves_their_key_out() {
	n := 5
	pres := [true, false, true, false, true]
	ci := column_with_absent(column_of_ints([i64(10), 11, 12, 13, 14]), pres)
	cf := column_with_absent(column_of_floats([0.5, 1.5, 2.5, 3.5, 4.5]), pres)
	assert ci.absent_count() == 2
	assert cf.absent_count() == 2
	ch := chunk_over(['g', 'a', 'b'], [column_of_ints([i64(1), 2, 3, 4, 5]), ci, cf], n) or {
		panic('chunk')
	}
	l := list_of_chunks([ch])
	for i in 0 .. n {
		if pres[i] {
			same_node(l.record(i), mk_shaped_map(col_shape(['g', 'a', 'b']), [mk_int(i64(i + 1)),
				mk_int(i64(10 + i)), mk_float(f64(i) + 0.5)]))
		} else {
			same_node(l.record(i), mk_map([mk_entry('g', mk_int(i64(i + 1)))]))
		}
	}
	g := l.gather_field(2, [4, 1, 0]) or { panic('gather') }
	assert g.len() == 3
	assert g.present_at(0) && !g.present_at(1) && g.present_at(2)
	assert g.float_value(0) == 4.5
	all := column_of_ints([i64(1), 2])
	assert voidptr(column_with_absent(all, [true, true])) == voidptr(all)
}

// cx-core-code#163 (columnar.md §5.4): a decimal128 field gathers like the other word kinds — each
// row's cell, in the rows' order, through any cursor, over uneven and empty chunks, a null where the
// record's cell is null — so a selection or a join over a list that carries a decimal column (every
// TPC-H table) answers a shaped list. Chunks of two scales gather to none (the walker keeps them).
fn test_a_decimal_field_gathers_each_rows_cell_through_any_cursor() {
	sh := col_shape(['a', 'p'])
	mk := fn [sh] (lo int, m int, scale i32, nulls bool) &Chunk {
		mut b := new_chunk_builder(sh)
		for i in lo .. lo + m {
			p := if nulls && i % 7 == 3 {
				mk_null()
			} else {
				dec(i % 5 == 1, scale, u64(i) * 1234567 + 89)
			}
			assert b.push([mk_int(i64(i)), p])
		}
		return b.seal()
	}
	plain := list_of_chunks([mk(0, 40, 2, false), mk(40, 0, 2, false), mk(40, 25, 2, false), mk(65, 30, 2, false)])
	gappy := list_of_chunks([mk(0, 40, 2, true), mk(40, 25, 2, false), mk(65, 30, 2, true)])
	single := list_of_chunks([mk(0, 95, 4, false)])
	assert plain.chunks[0].col(1).kind() == .decimal128
	assert gappy.chunks[0].col(1).kind() == .decimal128
	mut scattered := []int{}
	mut x := u64(11)
	for _ in 0 .. 300 {
		x = x * 6364136223846793005 + 1442695040888963407
		scattered << int((x >> 33) % 95)
	}
	in_order := []int{len: 95, init: index}
	mixed := [94, 0, 39, 40, 41, 64, 65, 66, 1, 2, 3, 64, 64, 94, 93, 92, 40]
	for l in [plain, gappy, single] {
		for rows in [scattered, in_order, mixed, [17], []int{}] {
			for c in [l.indexed_cursor(rows.len), l.cursor()] {
				g := l.gather_field_by(1, rows, c) or { panic('no gather of a decimal field') }
				assert g.len() == rows.len
				if rows.len > 0 {
					assert g.kind() == .decimal128
				}
				for i, r in rows {
					want := l.record(r).map_get('p') or { panic('no p') }
					same_node(g.cell(i), want)
				}
			}
		}
	}
	// two scales: no one decimal128 column holds them
	two := list_of_chunks([mk(0, 40, 2, false), mk(40, 25, 3, false)])
	if _ := two.gather_field_by(1, [0, 50], two.indexed_cursor(2)) {
		assert false, 'a field of two scales gathered into one column'
	}
}

// cx-core-code#163 lever 13 (TPC-H q14's $sep): a kernel writes a record's computed decimals and
// truths as whole columns — column_of_decimals of signed mantissas at one scale, column_of_bools —
// each cell the node the walker's value is (a decimal's fixed point, a bool), so a chunk over them
// reads the records the walker builds; a column of no rows is empty.
fn test_a_kernel_writes_decimal_and_bool_columns_whole() {
	m := [i64(12345), -250, 0, 9223372036854775807, -9223372036854775807, -1]
	d := column_of_decimals(m, 2)
	assert d.kind() == .decimal128 && d.scalar_type() == .decimal_type
	assert d.len() == m.len && d.decimal_scale() == 2
	for i, x in m {
		same_node(d.cell(i), mk_decimal_fix(DecFix{
			neg:   x < 0
			scale: 2
			mant:  if x < 0 { u64(-x) } else { u64(x) }
		}))
	}
	n := 70
	v := []bool{len: n, init: index % 3 == 0 || index == 69}
	b := column_of_bools(v)
	assert b.kind() == .boolean && b.scalar_type() == .bool_type && b.len() == n
	for i in 0 .. n {
		same_node(b.cell(i), mk_bool(v[i]))
	}
	ch := chunk_over(['rev', 'promo'], [column_of_decimals(m, 4), column_of_bools(v[..m.len])],
		m.len) or { panic('chunk') }
	l := list_of_chunks([ch])
	for i, x in m {
		same_node(l.record(i), mk_shaped_map(col_shape(['rev', 'promo']), [
			mk_decimal_fix(DecFix{
				neg:   x < 0
				scale: 4
				mant:  if x < 0 { u64(-x) } else { u64(x) }
			}),
			mk_bool(v[i]),
		]))
	}
	assert column_of_decimals([]i64{}, 3).len() == 0
	assert column_of_bools([]bool{}).len() == 0
}
