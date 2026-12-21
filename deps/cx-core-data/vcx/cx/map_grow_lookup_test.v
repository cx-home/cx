module cx

// map_grow_lookup_test.v — cx-core-code#133: a grown map's lookup tables
// confirm a hit against the entry's own key (grow_image_eq / grow_qkey_eq)
// instead of stored copies of its two key strings. Both lookups must answer
// exactly what a scan of the entries answers — the FIRST position whose
// key_str() (image) or map_index_key() (kind-qualified) is the probe — on
// plain buffers and on buffers a duplicate or a non-normalized key made
// non-plain, for every key kind, grown in place and copied.

fn grow_oracle_image(es []MapEntry, k string) int {
	for i, e in es {
		if e.key_str() == k {
			return i
		}
	}
	return -1
}

fn grow_oracle_kind(es []MapEntry, qk string) int {
	for i, e in es {
		if map_index_key(e) == qk {
			return i
		}
	}
	return -1
}

// grow_by_append builds the map one map_append_absent at a time past the
// index threshold (a duplicate kind-qualified key is appended through
// map_growable instead: map_append_absent's caller guarantees absence).
fn grow_by_append(es []MapEntry) Node {
	mut m := mk_map([]MapEntry{})
	mut seen := map[string]bool{}
	for i, e in es {
		qk := map_index_key(e)
		if qk in seen {
			m = map_growable(es[..i + 1])
		} else {
			m = map_append_absent(m, e)
		}
		seen[qk] = true
	}
	return m
}

fn grow_check(es []MapEntry, probes_image []string, probes_kind []string, label string) {
	for m in [grow_by_append(es), map_growable(es)] {
		mn := m.map_node()
		assert mn.entries().len == es.len, label
		ix := mn.idx
		if isnil(ix) || isnil(ix.grow) {
			continue
		}
		for n in [es.len, es.len / 2, es.len * 2 / 3, es.len * 2 / 3 + 1, map_index_threshold] {
			if n > es.len {
				continue
			}
			for k in probes_image {
				got := ix.image_pos(k, n) or { -1 }
				assert got == grow_oracle_image(es[..n], k), '${label}: image_pos(${k}, ${n})'
			}
			for qk in probes_kind {
				got := ix.kind_pos(qk, n) or { -1 }
				assert got == grow_oracle_kind(es[..n], qk), '${label}: kind_pos(${qk.replace('\x00', '|')}, ${n})'
			}
		}
	}
}

fn grow_probes(es []MapEntry) ([]string, []string) {
	mut im := ['', '0', '-0', '007', '7', '01', '1', '1.0', '1.5', 'true', 'false', 'null', 'missing',
		'é', 'é', '[1, 2]', '[1,2]']
	mut qk := []string{}
	for e in es {
		im << e.key_str()
		qk << map_index_key(e)
	}
	for kind in ['string', 'int', 'float', 'bool', 'array', 'sequence'] {
		for k in ['0', '7', '1', '1.5', 'true', 'é', 'é', '[1, 2]', 'x'] {
			qk << kind + '\x00' + k
		}
	}
	return im, qk
}

fn test_133_int_keys_plain() {
	mut es := []MapEntry{}
	for i in 0 .. 300 {
		es << mk_entry_kind('int', '${i - 150}', mk_bool(true))
	}
	im, qk := grow_probes(es)
	grow_check(es, im, qk, 'int plain')
	assert map_grown_plain(grow_by_append(es))
	// one kind, plain: no image table — an image probe derives through the
	// kind table (cx-core-code#133's lean grown set)
	for m in [grow_by_append(es), map_growable(es)] {
		g := m.map_node().idx.grow
		assert g.image.len == 0
		assert g.img_from == img_none
	}
}

fn test_133_one_kind_then_a_second_kind_builds_the_image_table_where_the_shape_ends() {
	mut es := []MapEntry{}
	for i in 0 .. 200 {
		es << mk_entry_kind('int', '${i}', mk_bool(true))
	}
	// the same images under a second kind: an image probe below 200 answers
	// the int entry, at or past it still the int entry (first wins), and a
	// string-only image only once the strings are in
	for i in 0 .. 100 {
		es << mk_entry_kind('string', '${i + 150}', mk_bool(true))
	}
	im, qk := grow_probes(es)
	grow_check(es, im, qk, 'one kind then two')
	g := grow_by_append(es).map_node().idx.grow
	assert g.img_from == 200
	assert g.image.len == g.mask + 1
	ms := map_growable(es).map_node().idx.grow
	assert ms.img_from == 200
}

fn test_133_one_kind_strings_with_unnormalized_probes() {
	mut es := []MapEntry{}
	for i in 0 .. 150 {
		es << mk_entry('w${i}', mk_bool(true))
	}
	es << mk_entry('é', mk_bool(true))
	es << mk_entry('café', mk_bool(true))
	mut im, qk := grow_probes(es)
	im << ['cafe\u0301', 'café', 'w', 'w1', 'w149', 'w150']
	grow_check(es, im, qk, 'one kind strings')
	assert grow_by_append(es).map_node().idx.grow.image.len == 0
}

fn test_133_mixed_kinds_same_image() {
	mut es := []MapEntry{}
	for i in 0 .. 120 {
		es << mk_entry_kind('int', '${i}', mk_int(i64(i)))
		es << mk_entry_kind('string', '${i}', mk_int(i64(i)))
		es << mk_entry_kind('float', '${i}.5', mk_int(i64(i)))
	}
	es << mk_entry_kind('bool', 'true', mk_int(1))
	es << mk_entry_kind('bool', 'false', mk_int(0))
	im, qk := grow_probes(es)
	grow_check(es, im, qk, 'mixed kinds')
}

fn test_133_duplicates_and_unnormalized_keys_make_the_buffer_non_plain() {
	mut es := []MapEntry{}
	for i in 0 .. 100 {
		es << mk_entry_kind('string', 'k${i}', mk_int(i64(i)))
	}
	// a decomposed é next to the composed one: one normalized identity
	es << mk_entry('é', mk_int(1))
	es << mk_entry('é', mk_int(2))
	for i in 0 .. 40 {
		es << mk_entry_kind('string', 'k${i}', mk_int(-1)) // duplicates
		es << mk_entry_kind('int', '${i}', mk_int(i64(i)))
	}
	im, qk := grow_probes(es)
	grow_check(es, im, qk, 'non-plain')
}

fn test_133_compound_keys() {
	mut es := []MapEntry{}
	for i in 0 .. 80 {
		es << mk_entry_compound('[${i}, ${i + 1}]', mk_bool(true))
		es << mk_entry_kind('string', '[${i}, ${i + 1}]', mk_bool(true))
	}
	es << mk_entry_compound('[1, 2]', mk_bool(true))
	im, qk := grow_probes(es)
	grow_check(es, im, qk, 'compound')
}

// cx-core-code#133 / cx-private#1869: a map entry is 56 B — key type, key
// value, value. A declaration-only entry's kind rides its value placeholder
// (mk_decl_value), never a field of every entry.
fn test_map_entry_is_56_bytes_and_a_declared_entry_round_trips() {
	assert sizeof(MapEntry) == 56
	d := mk_entry_decl('k', 'int')
	assert d.is_decl()
	assert d.decl_kind() == 'int'
	assert d.value.is_null()
	v := mk_entry('k', mk_int(1))
	assert !v.is_decl()
	assert v.decl_kind() == ''
	assert v.with_decl('').decl_kind() == ''
	assert v.with_decl('str').decl_kind() == 'str'
	assert mk_decl_value('').flags == 0
}
