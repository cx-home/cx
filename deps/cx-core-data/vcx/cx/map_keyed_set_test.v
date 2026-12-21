module cx

// map_keyed_set_test.v — cx-core-code#133: the int set store. A grown set of
// plain ints keeps its members' ints (MapGrow.ikeys) in place of 56 B entries.
// Every read must answer what the same set built as ordinary entries answers:
// entries() (built once, kept), len() (no build), both lookups, an insertion
// of a non-int (a copy into an ordinary buffer), a second insertion into an
// older value (a copy), and map_replace_present.

fn keyed_member(v i64) MapEntry {
	return MapEntry{
		key_type:  .int_type
		key_value: sv_of(v)
		value:     mk_bool(true)
	}
}

// keyed_set builds {0..n-1} through map_set_add_int from a grown set of the
// first 70 (an ordinary buffer: the first add converts it).
fn keyed_set(n int) Node {
	mut es := []MapEntry{}
	for i in 0 .. 70 {
		es << keyed_member(i64(i))
	}
	mut s := map_growable(es)
	for i in 70 .. n {
		r, had := map_set_add_int(s, i64(i)) or { panic('not a set of ints') }
		assert !had
		s = r
	}
	return s
}

fn test_133_keyed_set_reads_as_its_entries() {
	s := keyed_set(1000)
	m := s.map_node()
	assert m.idx.grow.keyed
	assert m.len() == 1000
	assert m.es.data == unsafe { nil }, 'len() must not build the entries'
	mut want := []MapEntry{}
	for i in 0 .. 1000 {
		want << keyed_member(i64(i))
	}
	got := m.entries()
	assert got.len == want.len
	for i, e in got {
		assert e.key_type == want[i].key_type && e.key_value.int_value() == want[i].key_value.int_value()
		assert e.value.is_scalar_node() && e.value.scalar_value().bool_value()
	}
	assert m.es.data != unsafe { nil }, 'entries() keeps what it built'
	assert m.entries().len == 1000
	assert m.entries()[999].key_value.int_value() == 999
}

fn test_133_keyed_lookups_answer_as_a_scan() {
	s := keyed_set(500)
	m := s.map_node()
	ix := m.idx
	assert ix.image_pos('7', 500) or { -1 } == 7
	assert ix.kind_pos('int\x00499', 500) or { -1 } == 499
	assert ix.kind_pos('int\x00499', 499) or { -1 } == -1, 'a position past the value is no hit'
	for probe in ['07', '-0', '+7', '7.0', '', '-', '99999999999999999999', 'x'] {
		assert ix.image_pos(probe, 500) or { -1 } == -1, probe
	}
	assert ix.kind_pos('string\x007', 500) or { -1 } == -1
	assert ix.kind_pos('int\x00-1', 500) or { -1 } == -1
	assert map_set_has_int(s, 250) or { false }
	assert !(map_set_has_int(s, 500) or { true })
	r, had := map_set_add_int(s, 3) or { panic('keyed') }
	assert had
	assert r.map_node().len() == 500
}

fn test_133_keyed_negative_and_extreme_ints() {
	mut s := keyed_set(80)
	for v in [i64(-1), i64(-9223372036854775807) - 1, i64(9223372036854775807)] {
		r, had := map_set_add_int(s, v) or { panic('keyed') }
		assert !had
		s = r
	}
	ix := s.map_node().idx
	assert ix.image_pos('-1', 83) or { -1 } == 80
	assert ix.image_pos('-9223372036854775808', 83) or { -1 } == 81
	assert ix.kind_pos('int\x009223372036854775807', 83) or { -1 } == 82
	assert ix.image_pos('9223372036854775808', 83) or { -1 } == -1
}

fn test_133_a_non_int_member_copies_into_an_ordinary_buffer() {
	s := keyed_set(100)
	t := map_append_absent(s, mk_entry_kind('string', 'a', mk_bool(true)))
	tm := t.map_node()
	assert !tm.idx.grow.keyed
	assert tm.len() == 101
	assert tm.entries()[100].key_value.string_value() == 'a'
	assert tm.entries()[42].key_value.int_value() == 42
	assert tm.idx.image_pos('a', 101) or { -1 } == 100
	assert tm.idx.kind_pos('int\x0042', 101) or { -1 } == 42
	// the keyed value it came from is untouched
	assert s.map_node().len() == 100
	assert s.map_node().idx.grow.keyed
}

fn test_133_two_insertions_into_one_keyed_value() {
	s := keyed_set(200)
	a, _ := map_set_add_int(s, 1000) or { panic('keyed') }
	b, _ := map_set_add_int(s, 2000) or { panic('keyed') }
	assert a.map_node().len() == 201
	assert b.map_node().len() == 201
	assert a.map_node().entries()[200].key_value.int_value() == 1000
	assert b.map_node().entries()[200].key_value.int_value() == 2000
	assert map_set_has_int(a, 1000) or { false }
	assert !(map_set_has_int(a, 2000) or { true })
	assert map_set_has_int(b, 2000) or { false }
	assert !(map_set_has_int(b, 1000) or { true })
	assert !(map_set_has_int(s, 1000) or { true })
	// map_append_absent of an int member onto the keyed value takes the store too
	c := map_append_absent(a, keyed_member(3000))
	assert c.map_node().idx.grow.keyed
	assert c.map_node().len() == 202
}

fn test_133_replace_present_on_a_keyed_set() {
	s := keyed_set(100)
	out := map_replace_present(s, 5, MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(5))
		value:     mk_int(-5)
	})
	om := out.map_node()
	assert om.len() == 100
	assert om.entries()[5].value.int_value() == -5
	assert om.idx.kind_pos('int\x005', 100) or { -1 } == 5
	assert s.map_node().entries()[5].value.is_scalar_node()
	assert map_set_shaped(s)
	assert !map_set_shaped(out)
}

// ── cx-core-data#87: an int-keyed map's ONE int-keyed index ──────────
//
// A wide map (map_index_threshold entries or more) whose every key is a plain
// int — a join lookup, `orderkey → priority` — built through mk_map_node gave
// every entry a slot in TWO string-keyed V maps (by_image `"12345"`, by_kind
// `"int\0" + "12345"`), each holding a fresh key string: ~345 B an entry,
// the largest part of TPC-H q9 / q12 / q21's peaks on cx-core-code#163. Such a
// map's indexes are now ONE int-keyed table; every answer stays the scan's.

// int87_entries: n entries keyed 1, 8, 15, … (7i + 1), each bound to a string.
fn int87_entries(n int) []MapEntry {
	mut es := []MapEntry{cap: n}
	for i in 0 .. n {
		es << MapEntry{
			key_type:  .int_type
			key_value: sv_of(i64(i) * 7 + 1)
			value:     mk_string('p${i % 5}')
		}
	}
	return es
}

// int87_scan_image / _kind: the ordered scan's answer — the FIRST entry whose
// image (a compound key never) / kind-qualified key is the probe.
fn int87_scan_image(es []MapEntry, k string) int {
	for i, e in es {
		if !e.is_compound() && e.key_str() == k {
			return i
		}
	}
	return -1
}

fn int87_scan_kind(es []MapEntry, qk string) int {
	for i, e in es {
		if map_index_key(e) == qk {
			return i
		}
	}
	return -1
}

// int87_probes: every entry's own two keys, and the spellings no int entry
// answers (non-canonical images, out-of-range ints, other kinds).
fn int87_probes(es []MapEntry) ([]string, []string) {
	mut imgs := []string{}
	mut qks := []string{}
	for e in es {
		imgs << e.key_str()
		qks << map_index_key(e)
	}
	for p in ['08', '-0', '+8', '8.0', ' 8', '', '-', 'x', '9223372036854775808', '-9223372036854775809',
		'99999999999999999999'] {
		imgs << p
		qks << 'int\x00' + p
	}
	for p in ['string\x008', 'float\x008', 'decimal\x008', 'in\x008', 'int', 'int\x00'] {
		qks << p
	}
	return imgs, qks
}

fn int87_assert_as_scan(label string, es []MapEntry, ix &MapIndexes) {
	imgs, qks := int87_probes(es)
	for k in imgs {
		assert (ix.image_pos(k, es.len) or { -1 }) == int87_scan_image(es, k), '${label}: image_pos(${k})'
	}
	for qk in qks {
		assert (ix.kind_pos(qk, es.len) or { -1 }) == int87_scan_kind(es, qk), '${label}: kind_pos(${qk.replace('\x00',
			'|')})'
	}
}

// The bar (cx-core-data#87): a 300,000-entry int-keyed map's indexes allocate
// well under the ~345 B an entry the two string-keyed indexes cost. Metered as
// the bytes allocated (monotone, immune to a collection) by building them over
// entries built beforehand.
fn test_87_int_keyed_indexes_allocate_under_a_bound() {
	n := 300000
	es := int87_entries(n)
	assert gc_total_allocated() > 0, 'no collector meters allocation'
	before := gc_total_allocated()
	ix := map_build_indexes(es)
	after := gc_total_allocated()
	per := f64(after - before) / f64(n)
	assert per < 32.0, 'the indexes of a ${n}-entry int-keyed map allocated ${per:.1f} B an entry'
	assert ix.image_pos('8', n) or { -1 } == 1
	assert ix.kind_pos('int\x00' + (i64(n - 1) * 7 + 1).str(), n) or { -1 } == n - 1
}

// An int-keyed map holds no string index: its keys are not copied as strings.
fn test_87_an_int_keyed_map_builds_no_string_index() {
	m := mk_map(int87_entries(200)).map_node()
	assert !isnil(m.idx)
	assert m.idx.by_image.len == 0 && m.idx.by_kind.len == 0, 'by_image ${m.idx.by_image.len}, by_kind ${m.idx.by_kind.len}'
}

// Every answer is the scan's: first position wins on a repeated key, a
// declaration-only entry is indexed like any other, the extreme ints answer,
// and no non-canonical image or other kind is a hit.
fn test_87_int_keyed_lookups_answer_as_a_scan() {
	mut es := int87_entries(150)
	es << MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(8))
		value:     mk_string('second')
	}
	es << MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(-9223372036854775807) - 1)
		value:     mk_string('min')
	}
	es << MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(9223372036854775807))
		value:     mk_string('max')
	}
	es << MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(-3))
		value:     mk_decl_value('string')
	}
	es << MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(0))
		value:     mk_string('zero')
	}
	n := mk_map(es)
	m := n.map_node()
	int87_assert_as_scan('int-keyed', es, m.idx)
	assert (n.map_get('8') or { mk_string('none') }).string_value() == 'p1'
	assert (n.map_get('-9223372036854775808') or { mk_string('none') }).string_value() == 'min'
	assert (n.map_get('0') or { mk_string('none') }).string_value() == 'zero'
	assert n.map_get('-3') == none, 'a declaration-only entry has no value'
	assert n.map_has('-3')
	assert !n.map_has('08') && !n.map_has('-0') && !n.map_has('2')
}

// A map with any key that is not a plain int keeps the two string indexes,
// and they answer as before.
fn test_87_a_mixed_map_keeps_the_string_indexes() {
	mut es := int87_entries(100)
	es << mk_entry_kind('string', '8', mk_string('s8'))
	es << mk_entry_kind('float', '1.5', mk_string('f'))
	m := mk_map(es).map_node()
	assert m.idx.by_kind.len > 0
	int87_assert_as_scan('mixed', es, m.idx)
	assert m.idx.kind_pos('string\x008', es.len) or { -1 } == 100
	assert m.idx.image_pos('8', es.len) or { -1 } == 1, 'the image answers the FIRST entry, the int'
}

// append_entry (cx-core-code stdlib_set.v's closure handover) answers what a
// rebuild over the grown entries answers: ints appended past the table's
// capacity, a repeated int (first position wins), then a string key, which
// turns the int-keyed index into the two string indexes.
fn test_87_append_entry_answers_as_a_rebuild() {
	mut es := int87_entries(100)
	mut ix := map_build_indexes(es)
	for i in 100 .. 1000 {
		e := MapEntry{
			key_type:  .int_type
			key_value: sv_of(i64(i) * 7 + 1)
			value:     mk_string('a')
		}
		ix.append_entry(e, es.len) or { panic(err) }
		es << e
	}
	dup := MapEntry{
		key_type:  .int_type
		key_value: sv_of(i64(8))
		value:     mk_string('dup')
	}
	ix.append_entry(dup, es.len) or { panic(err) }
	es << dup
	assert ix.int_keyed
	int87_assert_as_scan('appended ints', es, ix)
	s := mk_entry_kind('string', '8', mk_string('s'))
	ix.append_entry(s, es.len) or { panic(err) }
	es << s
	assert !ix.int_keyed
	int87_assert_as_scan('then a string', es, ix)
	assert ix.kind_pos('string\x008', es.len) or { -1 } == es.len - 1
	assert ix.image_pos('8', es.len) or { -1 } == 1
}

// append_entry refuses a position that is not the next one of an int-keyed
// index, and a grown map's index (shared by every value of its buffer).
fn test_87_append_entry_refuses_what_it_cannot_record() {
	mut ix := map_build_indexes(int87_entries(100))
	mut refused := false
	ix.append_entry(MapEntry{ key_type: .int_type, key_value: sv_of(i64(5)) }, 7) or { refused = true }
	assert refused
	mut gx := map_growable(int87_entries(100)).map_node().idx
	assert !isnil(gx.grow)
	refused = false
	gx.append_entry(MapEntry{ key_type: .int_type, key_value: sv_of(i64(5)) }, 100) or { refused = true }
	assert refused
}
