module cx

// map_valued_chunks_test.v — https://github.com/cx-home/cx-core-code/issues/461:
// a wide plain one-kind map whose values are not all `true` moves into the
// VALUED chunked store (map_chunk_store.v ValChunk) at its first full copy at
// or past map_valued_min entries: no full-buffer copy and no 1.5x slack from
// then on. The map answers exactly as the contiguous buffer did.
//   a — a fold of 12,000 string keys to string values is a valued store; every
//       key reads its own value through the index, the entries are in
//       insertion order, and a value grown from an older value is unchanged
//   b — below map_valued_min (one chunk, 2,048 members) the map stays a
//       contiguous buffer; 3,000 members are a valued store
//   c — a replace of a present key answers the replaced map (a contiguous
//       copy) and leaves the valued source as it was
//   d — an entry of another kind, a declaration and a set fold are not taken
//       into a valued store; a set fold is still the key-only set store
//   e — a value carrying an err propagates has_err through the valued store
//   f — two values grown from one value of the store each keep their own entry

fn mvc_fold(n int, tag string) Node {
	mut m := mk_empty_map()
	for i in 0 .. n {
		m = map_append_absent(m, mk_entry('k-${i}', mk_string('${tag}-${i}')))
	}
	return m
}

fn mvc_get(m Node, k string) ?Node {
	mn := m.map_node()
	ix := mn.idx
	if isnil(ix) || isnil(ix.grow) {
		for e in mn.entries() {
			if e.key_str() == k {
				return e.value
			}
		}
		return none
	}
	p := ix.grow.find('string\x00' + k, mn.len(), true) or { return none }
	return mn.entries()[p].value
}

fn test_a_a_wide_string_map_is_a_valued_store_and_reads_as_before() {
	m := mvc_fold(12000, 'v')
	assert m.map_node().len() == 12000
	assert map_is_valued_chunked(m), 'a: a fold of 12,000 string keys to strings is a valued chunked store'
	assert !map_set_is_chunked(m), 'a: a valued store is no set'
	assert !map_set_shaped(m), 'a: a valued store is not set-shaped'
	for i in [0, 1, 63, 64, 4095, 4096, 4097, 8191, 8192, 11999] {
		e := map_valued_entry_at(m, i) or { panic('a: no entry ${i}') }
		assert e.key_str() == 'k-${i}', 'a: entry ${i} key'
		assert e.value.string_value() == 'v-${i}', 'a: entry ${i} value'
		p := m.map_node().idx.grow.find('string\x00k-${i}', 12000, true) or {
			panic('a: k-${i} not found')
		}
		assert p == i, 'a: k-${i} at ${p}'
	}
	assert (m.map_node().idx.grow.find('string\x00k-12000', 12000, true) or { -1 }) == -1, 'a: absent key found'
	es := m.map_node().entries()
	assert es.len == 12000
	for i, e in es {
		assert e.key_str() == 'k-${i}' && e.value.string_value() == 'v-${i}', 'a: entries() ${i}'
	}
	// an older value of the same store keeps its own length and entries
	m2 := map_append_absent(m, mk_entry('k-12000', mk_string('v-12000')))
	assert m2.map_node().len() == 12001 && m.map_node().len() == 12000
	assert (m.map_node().idx.grow.find('string\x00k-12000', 12000, true) or { -1 }) == -1, 'a: the older value sees the newer entry'
}

fn test_b_below_the_threshold_the_map_stays_contiguous() {
	m := mvc_fold(1500, 'v')
	assert !map_is_valued_chunked(m), 'b: 1,500 entries stay in a contiguous buffer'
	assert m.map_node().entries()[1499].value.string_value() == 'v-1499'
	// https://github.com/cx-home/cx-core-code/issues/461 (the vmmap peak bar):
	// one chunk is 2,048 members, and a map moves at its first full copy past
	// one chunk — the contiguous growth below it (1.5x copies of the whole
	// buffer) was the fold's garbage the peak held; 3,000 is a valued store
	m3 := mvc_fold(3000, 'v')
	assert map_is_valued_chunked(m3), 'b: 3,000 entries are a valued chunked store (one chunk is 2,048 members)'
	assert m3.map_node().entries()[2999].value.string_value() == 'v-2999'
	for i in [0, 2047, 2048, 2049, 2999] {
		e := map_valued_entry_at(m3, i) or { panic('b: no entry ${i}') }
		assert e.key_str() == 'k-${i}' && e.value.string_value() == 'v-${i}', 'b: entry ${i}'
	}
}

fn test_c_a_replace_answers_a_copy_and_keeps_the_source() {
	m := mvc_fold(9000, 'v')
	assert map_is_valued_chunked(m)
	r := map_replace_present(m, 4500, mk_entry('k-4500', mk_string('new')))
	assert r.map_node().len() == 9000
	assert (mvc_get(r, 'k-4500') or { mk_string('') }).string_value() == 'new', 'c: the replaced value'
	assert (mvc_get(r, 'k-4501') or { mk_string('') }).string_value() == 'v-4501', 'c: a neighbour'
	assert (map_valued_entry_at(m, 4500) or { panic('c') }).value.string_value() == 'v-4500', 'c: the source changed'
	// the replaced map grows on as an ordinary map
	r2 := map_append_absent(r, mk_entry('k-9000', mk_string('v-9000')))
	assert r2.map_node().len() == 9001
	assert (mvc_get(r2, 'k-9000') or { mk_string('') }).string_value() == 'v-9000'
}

fn test_d_other_kinds_declarations_and_sets_are_not_valued_stores() {
	m := mvc_fold(9000, 'v')
	assert map_is_valued_chunked(m)
	// an int key into a string store: the store copies into an ordinary buffer
	x := map_append_absent(m, MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(7))
		value:     mk_string('seven')
	})
	assert !map_is_valued_chunked(x) && x.map_node().len() == 9001
	assert x.map_node().entries()[9000].value.string_value() == 'seven'
	assert x.map_node().entries()[8999].value.string_value() == 'v-8999'
	// a declaration into a valued store: an ordinary buffer
	d := map_append_absent(m, mk_entry_decl('k-decl', 'int'))
	assert !map_is_valued_chunked(d) && d.map_node().len() == 9001
	assert d.map_node().entries()[9000].is_decl()
	// a set fold is still the key-only set store
	mut s := mk_empty_map()
	for i in 0 .. 9000 {
		s = map_append_absent(s, mk_entry('s-${i}', mk_bool(true)))
	}
	assert map_set_is_chunked(s) && !map_is_valued_chunked(s) && map_set_shaped(s)
}

fn test_e_an_err_value_propagates_its_bit() {
	m := mvc_fold(9000, 'v')
	assert map_is_valued_chunked(m)
	assert m.flags & node_flag_has_err == 0
	bad := mk_element(Element{ name: 'err' })
	x := map_append_absent(m, mk_entry('k-bad', bad))
	assert map_is_valued_chunked(x)
	assert x.flags & node_flag_has_err != 0, 'e: has_err is lost through the valued store'
	y := map_append_absent(x, mk_entry('k-after', mk_string('ok')))
	assert y.flags & node_flag_has_err != 0, 'e: has_err is lost on the next append'
}

fn test_f_two_values_grown_from_one_keep_their_own_entry() {
	m := mvc_fold(9000, 'v')
	a := map_append_absent(m, mk_entry('k-a', mk_string('A')))
	b := map_append_absent(m, mk_entry('k-b', mk_string('B')))
	assert a.map_node().len() == 9001 && b.map_node().len() == 9001
	assert a.map_node().entries()[9000].key_str() == 'k-a'
	assert b.map_node().entries()[9000].key_str() == 'k-b'
	assert b.map_node().entries()[9000].value.string_value() == 'B'
	assert (mvc_get(a, 'k-b') or { mk_string('') }).string_value() == '', 'f: a sees b'
}
