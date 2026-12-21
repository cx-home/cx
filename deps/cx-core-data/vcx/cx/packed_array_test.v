module cx

// packed_array_test.v — mk_array_packed (https://github.com/cx-home/cx-core-code/issues/297):
// an array of 1..array_packed_max items is ONE heap block (the ArrayNode and its items
// buffer together), reads exactly as mk_array_node's, does not alias the caller's
// buffer, grows into a fresh buffer on a push, survives collections, and an explicit
// free of its items leaves the array whole.

fn pa_items(n int, tag string) []Node {
	mut out := []Node{cap: n}
	for i in 0 .. n {
		out << mk_string('${tag}-${i}')
	}
	return out
}

fn test_a_packed_array_is_one_block_holding_its_items() {
	for n in [1, 2, 10, 12, array_packed_max] {
		items := pa_items(n, 'v')
		p := mk_array_packed(items)
		an := p.array_node()
		base := u64(voidptr(an))
		d := u64(an.items.data)
		assert d > base && d <= base + 64, 'n=${n}: items buffer at ${d:x} is not inside the array block at ${base:x}'
		assert an.items.len == n && an.items.cap == n
		assert d != u64(items.data), 'the caller buffer is aliased'
		ref := mk_array_node(ArrayNode{ items: items })
		assert cx_emit_node_str(p, true) == cx_emit_node_str(ref, true), 'n=${n}: ${cx_emit_node_str(p, true)} vs ${cx_emit_node_str(ref, true)}'
		assert p.flags == ref.flags
	}
}

fn test_the_flags_are_the_items_flags() {
	e := mk_element(Element{ name: 'err', items: [mk_string('x')] })
	items := [mk_string('a'), e]
	assert mk_array_packed(items).flags == mk_array_node(ArrayNode{ items: items }).flags
}

fn test_no_items_or_many_items_is_mk_array_node() {
	e0 := mk_array_packed([]Node{})
	assert e0.array_node().items.len == 0
	many := pa_items(array_packed_max + 3, 'm')
	em := mk_array_packed(many)
	assert em.array_node().items.data == many.data
}

fn test_a_push_grows_into_a_fresh_buffer() {
	p := mk_array_packed(pa_items(2, 'a'))
	mut an := p.array_node()
	old := an.items.data
	an.items << mk_string('a-2')
	assert an.items.data != old
	assert an.items.len == 3
	for i, it in an.items {
		assert it.scalar_value().string_value() == 'a-${i}'
	}
}

fn test_an_explicit_free_of_packed_items_keeps_the_array() {
	p := mk_array_packed(pa_items(3, 'f'))
	mut an := p.array_node()
	unsafe { an.items.free() }
	gc_collect()
	q := mk_array_packed(pa_items(3, 'g'))
	assert q.array_node().items[0].scalar_value().string_value() == 'g-0'
	assert voidptr(p.array_node()) == voidptr(an)
	assert p.array_node().items[0].scalar_value().string_value() == 'f-0'
}

fn test_packed_arrays_survive_collections() {
	mut keep := []Node{}
	for r in 0 .. 20000 {
		kids := [mk_array_packed([mk_string('c${r}')]), mk_array_packed([mk_string('${r}.5'),
			mk_string('x')])]
		keep << mk_array_packed(kids)
		if r % 5000 == 0 {
			gc_collect()
		}
	}
	gc_collect()
	for r, row in keep {
		an := row.array_node()
		assert an.items.len == 2
		assert an.items[0].array_node().items[0].scalar_value().string_value() == 'c${r}'
		assert an.items[1].array_node().items[0].scalar_value().string_value() == '${r}.5'
	}
}
