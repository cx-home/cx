module cx

// map_shape_test.v — shape-shared record maps (map_shape.v; cx-private#1925,
// cx-core-data#46): a shaped map and the plain map of the same entries are
// one value to every reader.

fn shape_pair(keys []MapEntry, vals []Node) (Node, Node) {
	mut es := []MapEntry{cap: keys.len}
	for i, k in keys {
		es << MapEntry{
			key_type:  k.key_type
			key_value: k.key_value
			value:     vals[i]
		}
	}
	sh := mk_map_shape(keys) or { panic('no shape') }
	return mk_shaped_map(sh, vals), mk_map(es)
}

fn shape_keys_str(n int) []MapEntry {
	mut ks := []MapEntry{}
	for i in 0 .. n {
		ks << mk_entry('k${i}', mk_null())
	}
	return ks
}

fn shape_vals(n int) []Node {
	mut vs := []Node{}
	for i in 0 .. n {
		vs << if i % 3 == 0 { mk_int(i64(i)) } else if i % 3 == 1 { mk_string('v${i}') } else { mk_float(f64(i) + 0.5) }
	}
	return vs
}

fn assert_same_map(a Node, b Node) {
	assert a.map_is_shaped()
	assert !b.map_is_shaped()
	assert a.map_len() == b.map_len()
	ae := a.map_entries()
	be := b.map_entries()
	assert ae.len == be.len
	for i in 0 .. ae.len {
		assert ae[i].key_type == be[i].key_type
		assert ae[i].key_str() == be[i].key_str()
		assert ae[i].value.str() == be[i].value.str()
		ea := a.map_entry_at(i)
		assert ea.key_str() == be[i].key_str()
		assert a.map_value_at(i).str() == be[i].value.str()
		k := be[i].key_str()
		va := a.map_get(k) or { panic('shaped map_get ${k}') }
		vb := b.map_get(k) or { panic('plain map_get ${k}') }
		assert va.str() == vb.str()
		assert a.map_has(k)
	}
	assert a.map_get('absent-key') == none
	assert !a.map_has('absent-key')
	assert a.str() == b.str()
	assert cx_emit_node_str(a, true) == cx_emit_node_str(b, true)
	assert emit_ast_json_node(a) == emit_ast_json_node(b)
	ca := cx_node_canonical(a) or { panic(err.msg()) }
	cb := cx_node_canonical(b) or { panic(err.msg()) }
	assert ca == cb
}

fn test_shaped_equals_plain_small_and_wide() {
	for n in [2, 3, 7, 63, 64, 65, 200] {
		a, b := shape_pair(shape_keys_str(n), shape_vals(n))
		assert_same_map(a, b)
	}
}

// cx-core-data#91: a shaped map is read through three funnels (map_is_shaped,
// map_shape_or_nil, map_shaped_vals), so the record's stored layout can change
// behind them; a plain map and any other node answer not shaped, no shape, no
// values
fn test_a_shaped_map_reads_through_its_funnels() {
	for n in [2, 3, 9, 64, 65] {
		vals := shape_vals(n)
		a, b := shape_pair(shape_keys_str(n), vals)
		sh := a.map_shape_or_nil()
		assert !isnil(sh)
		assert sh.keys.len == n
		got := a.map_shaped_vals()
		assert got.len == n
		for i in 0 .. n {
			assert got[i].str() == vals[i].str()
			assert sh.keys[i].key_str() == 'k${i}'
		}
		assert !b.map_is_shaped()
		assert isnil(b.map_shape_or_nil())
		assert b.map_shaped_vals().len == 0
	}
	s := mk_string('not a map')
	assert !s.map_is_shaped()
	assert isnil(s.map_shape_or_nil())
	assert s.map_shaped_vals().len == 0
}

fn test_shape_refuses_what_cannot_be_shared() {
	assert mk_map_shape([mk_entry('a', mk_null())]) == none // one key
	assert mk_map_shape([mk_entry('a', mk_null()), mk_entry('a', mk_null())]) == none // duplicate
	assert mk_map_shape([mk_entry('a', mk_null()), mk_entry_decl('b', 'int')]) == none // declaration
}

// {1: a, '1': b}: two kinds, one image — the shape keeps both, and the
// image probe answers the FIRST, as the plain map's does
fn test_shaped_kind_strict_keys() {
	keys := [mk_entry_kind('int', '1', mk_null()), mk_entry('1', mk_null())]
	a, b := shape_pair(keys, [mk_string('a'), mk_string('b')])
	assert_same_map(a, b)
	va := a.map_get('1') or { panic('get') }
	assert va.string_value() == 'a'
}

// a put of a present key answers a map of the SAME shape and leaves the
// source as it was; a put of an absent key answers a plain map
fn test_shaped_put_present_and_absent() {
	a, _ := shape_pair(shape_keys_str(5), shape_vals(5))
	r := map_replace_present(a, 2, mk_entry('k2', mk_string('new')))
	assert r.map_is_shaped()
	assert r.map_shape_or_nil() == a.map_shape_or_nil()
	rv := r.map_get('k2') or { panic('get') }
	assert rv.string_value() == 'new'
	av := a.map_get('k2') or { panic('get') }
	assert av.str() == shape_vals(5)[2].str()
	g := map_append_absent(a, mk_entry('extra', mk_int(9)))
	assert !g.map_is_shaped()
	assert g.map_len() == 6
	assert a.map_len() == 5
	gv := g.map_get('extra') or { panic('get') }
	assert gv.int_value() == 9
}

// cx-core-data#91: a shaped map has no MapNode to write — map_unshared answers
// the plain map of the same entries (the shaped one untouched), and an in-place
// pass writes that
fn test_map_unshared_is_the_plain_map() {
	a, b := shape_pair(shape_keys_str(4), shape_vals(4))
	u := a.map_unshared()
	assert !u.map_is_shaped()
	assert a.map_is_shaped()
	mut m := u.map_node_mut()
	assert m.len() == 4
	assert u.str() == b.str()
	assert a.str() == b.str()
	p := b.map_unshared()
	assert p.map_raw() == b.map_raw() // a plain map is answered as it is
}

// cx-core-data#91: a shaped record is a ShapedMap of 16 B (its shape, a pointer
// to its values), not a MapNode; a plain map no longer carries the shaped
// record's words (88 -> 40 B)
fn test_a_shaped_record_is_sixteen_bytes() {
	assert sizeof(ShapedMap) == 16
	assert sizeof(MapNode) == 40
	assert sizeof(Node) == 24
	a, _ := shape_pair(shape_keys_str(3), shape_vals(3))
	assert a.flags & node_flag_shaped != 0
	assert a.shaped_map().shape.keys.len == 3
}


// the strict JSON parser makes a page of same-keyed objects shape-shared
// (one shape, made by the SECOND object with those keys: the first stays the
// plain map it was built as), the answer unchanged; a key set seen once makes
// no shape (a 1 KB request pays for none)
fn test_json_records_share_one_shape() {
	src := '[{"id": 1, "name": "a", "ok": true}, {"id": 2, "name": "b", "ok": false}, {"x": 1, "y": 2}, {"id": 3, "name": "c", "ok": true}]'
	v := json_parse_strict_value(src, JsonParseOpts{ max_depth: 64 }) or { panic(err.msg()) }
	items := if v.is_array_node() { v.array_node().items } else { v.element().items }
	assert items.len == 4
	assert !items[0].map_is_shaped()
	assert items[1].map_is_shaped()
	assert items[1].map_shape_or_nil() == items[3].map_shape_or_nil()
	assert !items[2].map_is_shaped()
	assert items[0].map_len() == 3
	n := items[1].map_get('name') or { panic('get') }
	assert n.string_value() == 'b'
	m := items[0].map_get('name') or { panic('get') }
	assert m.string_value() == 'a'
	// a `$tag` object is the lossless named encoding, never shaped
	el := json_parse_strict_value('{"\$tag": "p", "\$children": "x"}', JsonParseOpts{ max_depth: 64 }) or { panic(err.msg()) }
	assert !el.is_map_node() || !el.map_is_shaped()
}

// a conversion of shape-shared records reads every shaped map in place: no
// pass of `--from=json --to=json` (or to cx) builds an entry view (cx-private#1925:
// the views the passes built made convert.json_300k 3.6x slower on the loop's
// perf-pair, ea3f6ea6c), and the output is the plain records' output
fn test_conversion_builds_no_entry_view() {
	mut recs := []string{}
	for i in 0 .. 50 {
		recs << '{"id":${i},"name":"user-${i}","active":${i % 2 == 0},"score":${i}.5,"tags":{"a":${i},"b":"x"}}'
	}
	src := '[' + recs.join(',') + ']'
	for to in ['json', 'cx'] {
		before := map_entry_views_built
		out := convert_by_name(src, 'json', to, false) or { panic(err.msg()) }
		assert map_entry_views_built == before, 'json -> ${to} built ${map_entry_views_built - before} entry views'
		assert out.contains('user-49')
	}
}

// the entry view is built per call and never kept on the node (cx-private#1925:
// a cached view per record took `--from=json --to=json` on 300k records from
// 268 to 414 MB): map_node() answers a view equal to the plain map's entries;
// the walkers that read a shaped map in place (contains_fn_value,
// has_compound_key) never build one
fn test_entry_view_is_not_kept_and_walkers_read_in_place() {
	keys := shape_keys_str(7)
	s, p := shape_pair(keys, shape_vals(7))
	before := map_entry_views_built
	assert !contains_fn_value(s)
	assert !has_compound_key(s)
	assert map_entry_views_built == before
	v1 := s.map_node()
	assert map_entry_views_built == before + 1
	assert v1.len() == p.map_node().len()
	for i, e in v1.entries() {
		assert e.key_str() == p.map_node().entries()[i].key_str()
		assert e.value.str() == p.map_node().entries()[i].value.str()
	}
	assert s.map_is_shaped()
	// un-sharing answers a plain map of the same entries
	u := s.map_unshared()
	assert !u.map_is_shaped()
	assert u.map_node_mut().len() == 7
}

// cx-core-code#242: a reader that writes its records' values in place (csv:rows'
// row) builds each record and its values in ONE allocation
// (mk_shaped_map_block): the values sit right after the 16-byte record
// (cx-core-data#91), written through block_vals; the record is the value
// mk_shaped_map makes of the same values, and neither a push to its values'
// view nor a free of that view reaches the record.
fn test_a_block_record_holds_its_values() {
	keys := shape_keys_str(5)
	sh := mk_map_shape(keys) or { panic('no shape') }
	mut m := mk_shaped_map_block(sh)
	base := u64(voidptr(m))
	ss := u64((int(sizeof(ShapedMap)) + 7) & ~7)
	vp := m.block_vals()
	assert u64(voidptr(vp)) == base + ss, 'the values are not in the record block'
	for i in 0 .. 5 {
		assert unsafe { vp[i] }.is_null()
	}
	for i in 0 .. 5 {
		unsafe {
			vp[i] = mk_string('v${i}')
		}
	}
	got := mk_shaped_map_node(m)
	assert got.map_is_shaped()
	vals := got.map_shaped_vals()
	assert vals.len == 5
	assert vals.cap == 5
	assert vals.flags.has(.nofree)
	assert !vals.flags.has(.managed)
	// a push copies the values out, and a free of the copy or of the view
	// leaves the record whole
	mut vs := got.map_shaped_vals()
	vs << mk_int(9)
	assert u64(vs.data) != u64(voidptr(vp))
	unsafe { vs.free() }
	mut vs2 := got.map_shaped_vals()
	unsafe { vs2.free() }
	assert got.map_is_shaped()
	assert got.map_len() == 5
	assert (got.map_get('k4') or { panic('no k4') }).string_value() == 'v4'
	mut want := []Node{}
	for i in 0 .. 5 {
		want << mk_string('v${i}')
	}
	a, plain := shape_pair(keys, want)
	assert a.str() == got.str()
	assert_same_map(got, plain)
}
