module cx

// packed_element_test.v — mk_element_packed (https://github.com/cx-home/cx-platform-store/issues/29):
// an element with 1..element_packed_max items is ONE heap block (the Element and its
// items buffer together), reads exactly as mk_element's, does not alias the caller's
// buffer, grows into a fresh buffer on a push, survives collections, and an explicit
// free of its items leaves the element whole.

fn pk_items(n int, tag string) []Node {
	mut out := []Node{cap: n}
	for i in 0 .. n {
		out << mk_string('${tag}-${i}')
	}
	return out
}

fn test_a_packed_element_is_one_block_holding_its_items() {
	for n in 1 .. element_packed_max + 1 {
		items := pk_items(n, 'v')
		p := mk_element_packed('customer', []Attribute{}, items)
		el := p.element()
		base := u64(voidptr(el))
		d := u64(el.items.data)
		assert d > base && d < base + 256, 'n=${n}: items buffer at ${d:x} is not inside the element block at ${base:x}'
		assert el.items.len == n && el.items.cap == n
		assert d != u64(items.data), 'the caller buffer is aliased'
		ref := mk_element(Element{ name: 'customer', items: items })
		assert cx_emit_node_str(p, true) == cx_emit_node_str(ref, true), 'n=${n}: ${cx_emit_node_str(p, true)} vs ${cx_emit_node_str(ref, true)}'
		assert p.flags == ref.flags
	}
}

fn test_no_items_or_many_items_is_mk_element() {
	e0 := mk_element_packed('x', []Attribute{}, []Node{})
	assert e0.element().items.len == 0
	many := pk_items(element_packed_max + 3, 'm')
	em := mk_element_packed('x', []Attribute{}, many)
	assert em.element().items.data == many.data
}

fn test_a_push_grows_into_a_fresh_buffer() {
	p := mk_element_packed('row', []Attribute{}, pk_items(2, 'a'))
	mut el := p.element_mut()
	old := el.items.data
	el.items << mk_string('a-2')
	assert el.items.data != old
	assert el.items.len == 3
	for i, it in el.items {
		assert it.scalar_value().string_value() == 'a-${i}'
	}
}

fn test_an_explicit_free_of_packed_items_keeps_the_element() {
	p := mk_element_packed('row', []Attribute{}, pk_items(3, 'f'))
	mut el := p.element_mut()
	unsafe { el.items.free() }
	gc_collect()
	q := mk_element_packed('row', []Attribute{}, pk_items(3, 'g'))
	assert q.element().items[0].scalar_value().string_value() == 'g-0'
	assert p.element().name == 'row'
}

fn test_packed_elements_survive_collections() {
	mut keep := []Node{}
	for r in 0 .. 20000 {
		kids := [mk_element_packed('customer', []Attribute{}, [mk_string('c${r}')]),
			mk_element_packed('total', []Attribute{}, [mk_string('${r}.5')])]
		keep << mk_element_packed('row', []Attribute{}, kids)
		if r % 5000 == 0 {
			gc_collect()
		}
	}
	gc_collect()
	for r, row in keep {
		el := row.element()
		assert el.items.len == 2
		assert el.items[0].element().items[0].scalar_value().string_value() == 'c${r}'
		assert el.items[1].element().items[0].scalar_value().string_value() == '${r}.5'
	}
}

// mk_element_packed_at: a parent and its children laid out in ONE block (the row of a
// document and its field children, https://github.com/cx-home/cx-platform-store/issues/29)
// read exactly as mk_element's, and a child held alone keeps the block through
// collections (its Element is an interior address of the block).
fn pk_child_held_alone() Node {
	c0 := pk_items(1, 'c')
	c1 := pk_items(1, 'd')
	b0 := element_packed_bytes(1)
	b1 := element_packed_bytes(1)
	bp := element_packed_bytes(2)
	blk := unsafe { vcalloc(bp + b0 + b1) }
	k0 := mk_element_packed_at(blk, bp, 'customer', []Attribute{}, c0)
	k1 := mk_element_packed_at(blk, bp + b0, 'total', []Attribute{}, c1)
	row := mk_element_packed_at(blk, 0, 'row', []Attribute{}, [k0, k1])
	ref := mk_element(Element{
		name:  'row'
		items: [mk_element(Element{ name: 'customer', items: c0 }),
			mk_element(Element{ name: 'total', items: c1 })]
	})
	assert cx_emit_node_str(row, true) == cx_emit_node_str(ref, true), '${cx_emit_node_str(row, true)} vs ${cx_emit_node_str(ref, true)}'
	assert row.flags == ref.flags
	assert voidptr(row.element()) == blk
	assert u64(voidptr(row.element().items[1].element())) == u64(blk) + u64(bp + b0)
	return row.element().items[1]
}

fn test_a_parent_and_its_children_in_one_block() {
	held := pk_child_held_alone()
	for _ in 0 .. 3 {
		gc_collect()
		_ := pk_items(64, 'z')
	}
	assert held.element().name == 'total'
	assert held.element().items[0].scalar_value().string_value() == 'd-0'
}
