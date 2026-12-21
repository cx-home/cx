module cx

// map_replace_present_test.v — cx-core-data#44 (RULED: 1241-a): replacing the
// value of a PRESENT key in a wide map shares the source's lookup tables
// instead of rehashing every key, and leaves the source untouched.

fn wide_map(n int) Node {
	mut es := []MapEntry{}
	for i in 0 .. n {
		es << mk_entry_kind('string', 'k${i}', mk_int(i64(i)))
	}
	return map_growable(es)
}

fn test_44_a_present_key_replacement_shares_the_lookup_index() {
	src := wide_map(200)
	out := map_replace_present(src, 7, mk_entry_kind('string', 'k7', mk_int(-1)))
	// cx-core-code#411: the answer is a logged value of the source's buffer,
	// read through the log's own index — the same tables
	assert out.map_node().idx.grow == src.map_node().idx.grow, 'the lookup tables were rebuilt'
	assert out.map_node().entries()[7].value.scalar_value().int_value() == -1
	assert src.map_node().entries()[7].value.scalar_value().int_value() == 7, 'the source changed'
	ix := out.map_node().idx
	assert ix.kind_pos(map_index_key(mk_entry_kind('string', 'k7', mk_int(0))), 200) or { -1 } == 7
	assert ix.image_pos('k199', 200) or { -1 } == 199
	assert map_grown_plain(out)
}

fn test_44_an_insertion_after_a_replacement_copies_and_stays_correct() {
	src := wide_map(200)
	out := map_replace_present(src, 3, mk_entry_kind('string', 'k3', mk_int(33)))
	grown := map_append_absent(out, mk_entry_kind('string', 'new', mk_int(1)))
	g := grown.map_node()
	assert g.entries().len == 201
	assert g.entries()[3].value.scalar_value().int_value() == 33
	assert g.idx.image_pos('new', 201) or { -1 } == 200
	// the source's own buffer still grows in place, unaffected
	grown2 := map_append_absent(src, mk_entry_kind('string', 'other', mk_int(2)))
	assert grown2.map_node().entries()[3].value.scalar_value().int_value() == 3
	assert grown2.map_node().idx.image_pos('new', 201) == none
}

fn test_44_a_set_shaped_buffer_is_not_set_shaped_through_a_replacement() {
	mut es := []MapEntry{}
	for i in 0 .. 100 {
		es << mk_entry_kind('string', 'm${i}', mk_bool(true))
	}
	src := map_growable(es)
	assert map_set_shaped(src)
	out := map_replace_present(src, 0, mk_entry_kind('string', 'm0', mk_bool(false)))
	assert !map_set_shaped(out)
}

// ── cx-core-code#411: the replace log ────────────────────────────────────

fn rl_int(e MapEntry) i64 {
	return e.value.scalar_value().int_value()
}

// rl_fold replaces keys k(i % width) with i for i in from .. to, a chain of
// puts each from the previous answer (a fold's accumulator)
fn rl_fold(m Node, from int, to int, width int) Node {
	mut acc := m
	for i in from .. to {
		at := i % width
		acc = map_replace_present(acc, at, mk_entry_kind('string', 'k${at}', mk_int(i64(i))))
	}
	return acc
}

// rl_expect is the map a rebuild gives: k(j) bound to the last i < to with
// i % width == j (or j itself when no put reached it)
fn rl_expect(width int, from int, to int) Node {
	mut es := []MapEntry{}
	for j in 0 .. width {
		mut v := i64(j)
		for i in from .. to {
			if i % width == j {
				v = i64(i)
			}
		}
		es << mk_entry_kind('string', 'k${j}', mk_int(v))
	}
	return mk_map(es)
}

fn test_411_a_fold_of_replacing_puts_reads_as_the_rebuilt_map() {
	src := wide_map(200)
	// 1,000 puts: the log (100 records for a 200-key map) folds into a fresh
	// buffer several times on the way
	out := rl_fold(src, 0, 1000, 200)
	want := rl_expect(200, 0, 1000)
	assert out.str() == want.str()
	assert out.map_node().entries().len == 200
	for j in 0 .. 200 {
		assert out.map_entry_at(j).key_value.str() == 'k${j}'
		assert out.map_value_at(j).scalar_value().int_value() == 800 + j
		v := out.map_get('k${j}') or { panic('k${j} absent') }
		assert v.scalar_value().int_value() == 800 + j
	}
	// the source is untouched
	for j in 0 .. 200 {
		assert rl_int(src.map_node().entries()[j]) == j
	}
}

fn test_411_a_logged_value_reads_without_building_its_entries() {
	src := wide_map(200)
	out := rl_fold(src, 0, 30, 200)
	assert map_is_logged(out)
	m := out.map_node()
	assert unsafe { m.es.data == nil }, 'a logged value carries no entry data'
	assert m.len() == 200
	e := map_logged_entry_at(out, 12) or { panic('not logged') }
	assert rl_int(e) == 12
	assert out.map_value_at(29).scalar_value().int_value() == 29
	assert out.map_value_at(30).scalar_value().int_value() == 30
	assert unsafe { m.es.data == nil }, 'a positional read built the entries'
	assert out.str() == rl_expect(200, 0, 30).str()
	// a generic read builds the list once and keeps it on the node
	es := m.entries()
	assert es.len == 200
	assert unsafe { m.es.data != nil }
	assert m.es.cap >= m.es.len
	assert rl_int(es[29]) == 29
}

fn test_411_an_older_value_keeps_its_own_values_and_a_branch_put_is_its_own() {
	src := wide_map(200)
	mid := rl_fold(src, 0, 40, 200)
	// a put from mid's lineage, then from mid again: the second loses the
	// log's claim and copies, and neither sees the other's record
	a := map_replace_present(mid, 5, mk_entry_kind('string', 'k5', mk_int(-5)))
	b := map_replace_present(mid, 6, mk_entry_kind('string', 'k6', mk_int(-6)))
	assert a.map_value_at(5).scalar_value().int_value() == -5
	assert a.map_value_at(6).scalar_value().int_value() == 6
	assert b.map_value_at(5).scalar_value().int_value() == 5
	assert b.map_value_at(6).scalar_value().int_value() == -6
	// the fold goes on from `a`; mid and b still read their own
	end := rl_fold(a, 40, 700, 200)
	// (every key is put again between 40 and 700, k5 last at 605)
	assert end.str() == rl_expect(200, 40, 700).str()
	for j in 0 .. 200 {
		assert mid.map_value_at(j).scalar_value().int_value() == j
	}
	assert mid.str() == rl_expect(200, 0, 40).str()
	assert src.str() == wide_map(200).str()
	// an absent key appended to a logged value of the newest length shares
	// the buffer, and keeps the log's records
	c := map_append_absent(a, mk_entry_kind('string', 'new', mk_int(1)))
	assert c.map_node().len() == 201
	assert c.map_value_at(5).scalar_value().int_value() == -5
	assert c.map_value_at(200).scalar_value().int_value() == 1
	v := c.map_get('new') or { panic('new absent') }
	assert v.scalar_value().int_value() == 1
	assert c.map_node().idx.image_pos('new', 201) or { -1 } == 200
	assert a.map_get('new') == none
	// a replacement in the appended value, then an append from the older one
	d := map_replace_present(c, 200, mk_entry_kind('string', 'new', mk_int(2)))
	assert d.map_value_at(200).scalar_value().int_value() == 2
	assert c.map_value_at(200).scalar_value().int_value() == 1
	e := map_append_absent(a, mk_entry_kind('string', 'other', mk_int(3)))
	assert e.map_node().len() == 201
	assert e.map_get('new') == none
	assert e.map_value_at(5).scalar_value().int_value() == -5
	assert e.map_value_at(200).scalar_value().int_value() == 3
}

fn rl_reader(m Node, rounds int) int {
	mut bad := 0
	for _ in 0 .. rounds {
		for j in 0 .. 200 {
			if m.map_value_at(j).scalar_value().int_value() != i64(j) + 1000 {
				bad++
			}
		}
	}
	return bad
}

fn test_411_readers_of_an_older_value_in_other_threads_see_it_unchanged() {
	src := wide_map(200)
	mut es := []MapEntry{}
	for j in 0 .. 200 {
		es << mk_entry_kind('string', 'k${j}', mk_int(i64(j) + 1000))
	}
	// base: every key replaced once, logged (100 records fold once on the way)
	mut base := src
	for j in 0 .. 200 {
		base = map_replace_present(base, j, es[j])
	}
	mut ths := []thread int{}
	for _ in 0 .. 4 {
		ths << spawn rl_reader(base, 50)
	}
	end := rl_fold(base, 0, 5000, 200)
	for th in ths {
		assert th.wait() == 0
	}
	assert end.str() == rl_expect(200, 0, 5000).str()
	assert base.str() == mk_map(es).str()
}
