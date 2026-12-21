module code

import cx

// native_given_inline_test.v — https://github.com/cx-home/cx-core-code/issues/371
// (second cut): a ready native call that gives one or two values (NIn.give: a
// string argument, a small record) made a V map for them — the map's buckets
// on the heap at every such call; the connector walk's ~67,000 small native
// calls made one each (c--digits-from, c--kind-key: one string given a call).
// A call's first four given values now sit inline in its NGiven; the map is
// made at the fifth.
//   a — a fresh call that gives one value allocates under 256 bytes for it
//       (before: the map's, ~1 KB)
//   b — the answers: given_of finds each of six given values (inline and in
//       the map), a forgotten one (inline and in the map) is gone, the others
//       stay

fn ngi_bytes_per_one_give() u64 {
	n := 400
	s := cx.mk_string('rec-000001')
	before := gc_total_allocated()
	for i in 0 .. n {
		mut ni := NIn{}
		ni.give(u64(0x1000 + 16 * i), s)
	}
	return (gc_total_allocated() - before) / u64(n)
}

fn test_a_one_given_value_makes_no_map() {
	per := ngi_bytes_per_one_give()
	println('ngi a: ${per} bytes a call that gives one value')
	assert per < 256, 'a: a call that gave one value allocated ${per} bytes (a map for one entry)'
}

fn test_b_given_values_are_found_and_forgotten_inline_and_in_the_map() {
	mut ni := NIn{}
	mut nodes := []cx.Node{}
	for i in 0 .. 6 {
		nodes << cx.mk_string('v-${i}')
		ni.give(u64(0x2000 + 16 * i), nodes[i])
	}
	for i in 0 .. 6 {
		got := ni.given_of(u64(0x2000 + 16 * i)) or {
			assert false, 'b: given ${i} not found'
			continue
		}
		assert render_canonical(got) == render_canonical(nodes[i]), 'b: given ${i} answered another node'
	}
	// one inline, one in the map
	native_given_forget(mut ni.gv, u64(0x2000 + 16 * 1))
	native_given_forget(mut ni.gv, u64(0x2000 + 16 * 5))
	for i in 0 .. 6 {
		found := if _ := ni.given_of(u64(0x2000 + 16 * i)) { true } else { false }
		assert found == (i != 1 && i != 5), 'b: given ${i} found=${found} after the forget'
	}
	// a given address given again answers the newer node
	again := cx.mk_string('again')
	ni.give(u64(0x2000), again)
	got0 := ni.given_of(u64(0x2000)) or { panic('b: given 0 lost') }
	assert render_canonical(got0) == render_canonical(again), 'b: a re-given address kept the old node'
}
