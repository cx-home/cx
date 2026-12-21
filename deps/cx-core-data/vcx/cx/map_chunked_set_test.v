module cx

// map_chunked_set_test.v — cx-core-code#133: the key-only set store
// (map_chunk_store.v). A grown one-kind set of strings (or floats, dates…)
// keeps its members as 32 B keys in fixed chunks. Every read must answer what
// the same set built as ordinary entries answers: entries() (built once,
// kept), len() (no build), both probes, prefix isolation (an older value
// never sees a later member), an insertion of another kind (a copy into an
// ordinary buffer, the source untouched), map_replace_present, and growth
// across chunk boundaries.

fn str_member(i int) MapEntry {
	return mk_entry('k${i}', mk_bool(true))
}

// set_add is the set:add path (stdlib_set.v): the kind-qualified probe, then
// map_append_absent_q of an absent member.
fn set_add(s Node, e MapEntry) Node {
	qk := map_index_key(e)
	m := s.map_node()
	if !isnil(m.idx) {
		if _ := m.idx.kind_pos(qk, m.len()) {
			return s
		}
	}
	return map_append_absent_q(s, e, qk)
}

// str_set builds {k0..k(n-1)} as set:add does, from a grown set of the first
// 70 (an ordinary buffer: its first copy converts it).
fn str_set(n int) Node {
	mut es := []MapEntry{}
	for i in 0 .. 70 {
		es << str_member(i)
	}
	mut s := map_growable(es)
	for i in 70 .. n {
		s = set_add(s, str_member(i))
	}
	return s
}

fn test_133_chunked_set_reads_as_its_entries() {
	n := 10000 // three chunks: 4,096 x 2 < 10,000
	s := str_set(n)
	assert map_set_is_chunked(s)
	m := s.map_node()
	assert m.len() == n
	assert m.es.data == unsafe { nil }, 'len() must not build the entries'
	got := m.entries()
	assert got.len == n
	for i, e in got {
		assert e.key_type == .string_type
		assert e.key_value.string_value() == 'k${i}', 'member ${i}'
		assert e.value.is_scalar_node() && e.value.scalar_value().bool_value()
	}
	assert m.es.data != unsafe { nil }, 'entries() keeps what it built'
	assert m.entries().len == n
	assert map_set_shaped(s)
	assert map_grown_plain(s)
	k := map_set_member_key_at(s, 4097) or { panic('no member 4097') }
	assert k.key_value.string_value() == 'k4097'
	assert map_set_member_key_at(s, n) == none
}

fn test_133_chunked_lookups_answer_as_a_scan() {
	n := 5000
	s := str_set(n)
	ix := s.map_node().idx
	assert ix.image_pos('k7', n) or { -1 } == 7
	assert ix.image_pos('k4999', n) or { -1 } == 4999
	assert ix.kind_pos('string\x00k4096', n) or { -1 } == 4096
	assert ix.kind_pos('string\x00k4999', 4999) or { -1 } == -1, 'a position past the value is no hit'
	for probe in ['k', 'K7', 'k 7', '', 'k5000', '7'] {
		assert ix.image_pos(probe, n) or { -1 } == -1, probe
	}
	assert ix.kind_pos('int\x007', n) or { -1 } == -1, 'another kind is no member'
	assert ix.kind_pos('string\x00', n) or { -1 } == -1
	// a present member answers the set itself
	s2 := set_add(s, str_member(123))
	assert s2.map_node().len() == n
}

fn test_133_chunked_prefix_isolation() {
	old := str_set(4100)
	mut s := old
	for i in 4100 .. 9000 {
		s = set_add(s, str_member(i))
	}
	assert old.map_node().len() == 4100
	assert s.map_node().len() == 9000
	oix := old.map_node().idx
	assert oix.image_pos('k4099', 4100) or { -1 } == 4099
	assert oix.image_pos('k4100', 4100) or { -1 } == -1, 'the older value never sees a later member'
	assert s.map_node().idx.image_pos('k8999', 9000) or { -1 } == 8999
	// a second insertion into the OLDER value copies: both answers are right
	alt := set_add(old, str_member(777777))
	assert alt.map_node().len() == 4101
	assert alt.map_node().idx.image_pos('k777777', 4101) or { -1 } == 4100
	assert alt.map_node().idx.image_pos('k4100', 4101) or { -1 } == -1
	assert s.map_node().idx.image_pos('k777777', 9000) or { -1 } == -1
	assert old.map_node().len() == 4100
}

fn test_133_chunked_other_kind_copies_out() {
	n := 300
	s := str_set(n)
	assert map_set_is_chunked(s)
	t := set_add(s, MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(7))
		value:     mk_bool(true)
	})
	assert !map_set_is_chunked(t)
	tm := t.map_node()
	assert tm.len() == n + 1
	assert tm.entries().len == n + 1
	assert tm.entries()[n].key_value.int_value() == 7
	assert tm.idx.kind_pos('int\x007', n + 1) or { -1 } == n
	assert tm.idx.kind_pos('string\x00k5', n + 1) or { -1 } == 5
	// the source is untouched
	assert map_set_is_chunked(s)
	assert s.map_node().len() == n
	// a non-member value (a map entry bound to something else) copies out too
	u := set_add(s, mk_entry('k_value', mk_int(1)))
	assert !map_set_is_chunked(u)
	assert u.map_node().len() == n + 1
	assert u.map_node().entries()[n].value.int_value() == 1
}

fn test_133_chunked_replace_present_rebuilds() {
	n := 200
	s := str_set(n)
	r := map_replace_present(s, 5, mk_entry('k5', mk_bool(true)))
	rm := r.map_node()
	assert rm.len() == n
	assert rm.entries()[5].key_value.string_value() == 'k5'
	assert rm.idx.image_pos('k199', n) or { -1 } == 199
	assert s.map_node().len() == n
}

fn test_133_chunked_float_kind() {
	mut es := []MapEntry{}
	for i in 0 .. 70 {
		es << MapEntry{
			key_type:  .float_type
			key_value: sv_of(f64(i) + 0.5)
			value:     mk_bool(true)
		}
	}
	mut s := map_growable(es)
	for i in 70 .. 3000 {
		s = set_add(s, MapEntry{
			key_type:  .float_type
			key_value: sv_of(f64(i) + 0.5)
			value:     mk_bool(true)
		})
	}
	assert map_set_is_chunked(s)
	m := s.map_node()
	assert m.len() == 3000
	e := m.entries()[2999]
	assert e.key_type == .float_type
	assert e.key_value.float_value() == 2999.5
	img := scalar_value_str(sv_of(f64(1234.5)))
	assert m.idx.image_pos(img, 3000) or { -1 } == 1234
	assert m.idx.kind_pos('float\x00' + img, 3000) or { -1 } == 1234
	assert m.idx.kind_pos('string\x00' + img, 3000) or { -1 } == -1
}
