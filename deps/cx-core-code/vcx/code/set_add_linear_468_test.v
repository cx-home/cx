module code

import cx

// set_add_linear_468_test.v — https://github.com/cx-home/cx-core-code/issues/468:
// a ?reduce that grows a string set with [$set:add] ran in time quadratic in
// the set's size (20,000 members 3.2 s, 50,000 past 20 s) where the same fold
// of [$map-put] is linear. A grown string set lives in the key-only chunked
// store (cx-core-data map_chunk_store.v): its node's `es` names no buffer and
// entries() builds every member's entry (and keeps them on the node).
// set_native_add_remove read the operand's entries() before its grown-set
// path, so each add built all n entries of the set it was given.
//
// The bound is a count, not a time: across adds onto a grown string set, the
// set each add was given must still hold no built entry list afterwards (its
// `es` names no buffer). Each add that built one counts; the bar is zero.
// And the bytes an add allocates at 12,000 members are within 2x of those at
// 2,000 and under 4 KB (the #375 bound for map:put).

fn sl468_add(s cx.Node, i int) cx.Node {
	return set_native_add_remove([s, cx.mk_string('m${i}')], 'add')
}

// sl468_built reports whether the set's members were built into an entry list
fn sl468_built(s cx.Node) bool {
	m := meta_unwrap(s).map_node()
	return m.es.len > 0 && unsafe { m.es.data != nil }
}

fn sl468_fold(n int) cx.Node {
	mut acc := cx.mk_empty_map()
	for i in 0 .. n {
		acc = sl468_add(acc, i)
	}
	return acc
}

fn sl468_bytes_per_add(s cx.Node, from int) u64 {
	mut acc := s
	before := gc_total_allocated()
	for i in from .. from + 200 {
		acc = sl468_add(acc, i)
	}
	return (gc_total_allocated() - before) / 200
}

fn test_set_add_costs_the_same_at_any_size() {
	b2 := sl468_bytes_per_add(sl468_fold(2000), 2000)
	b12 := sl468_bytes_per_add(sl468_fold(12000), 12000)
	assert b12 < 4096 && b12 <= 2 * b2 + 512, 'an add allocates ${b2} bytes at 2,000 members and ${b12} at 12,000 (the set is built per add)'
}

fn test_set_add_onto_a_grown_string_set_builds_no_entry_list() {
	mut acc := sl468_fold(5000)
	// the set reached the key-only store — else the count below says nothing
	assert cx.map_set_shaped(meta_unwrap(acc))
	assert !sl468_built(acc), 'the grown set holds a built entry list before the adds'
	mut built := 0
	for i in 5000 .. 5400 {
		prev := acc
		acc = sl468_add(acc, i)
		if sl468_built(prev) {
			built++
		}
	}
	assert built == 0, '${built} of 400 adds built the whole set (want 0)'
	// the members are all there, in order, once each
	assert meta_unwrap(acc).map_node().len() == 5400
	again := sl468_add(acc, 17)
	assert meta_unwrap(again).map_node().len() == 5400
	k := cx.map_set_member_key_at(acc, 5399) or { panic('no member 5399') }
	assert k.key_value.string_value() == 'm5399'
}

// a non-set operand still refuses before the member is looked at, and a
// refused member still refuses (the operand check moved, its order did not)
fn test_set_add_refusals_keep_their_order() {
	r1 := set_native_add_remove([cx.mk_string('x'), cx.mk_empty_map()], 'add')
	assert is_err_node(r1)
	assert render_canonical(r1).contains('every set operand must be a set')
	r2 := set_native_add_remove([cx.mk_empty_map(), cx.mk_empty_map()], 'add')
	assert is_err_node(r2)
	assert !render_canonical(r2).contains('every set operand must be a set')
}
