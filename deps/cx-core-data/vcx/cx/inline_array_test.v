module cx

// inline_array_test.v — mk_array_inline (https://github.com/cx-home/cx-core-data/issues/99;
// bar: "a two-element array value costs no more memory than CPython's 2-tuple (64 B)"):
// an array of 1..array_inline_max items is its items alone in ONE heap block — no
// ArrayNode and no V array header in front of them — so a pair is 48 B. It reads
// exactly as mk_array_node's through array_items / array_len and through
// array_node() (a view built for the caller), does not alias the caller's buffer,
// names itself by one address (array_id), and survives collections.

fn ia_items(n int, tag string) []Node {
	mut out := []Node{cap: n}
	for i in 0 .. n {
		out << mk_string('${tag}-${i}')
	}
	return out
}

// THE SIZE WITNESS: bytes allocated for 4096 pairs, read as bytes allocated since
// the last collection with no collection in between.
fn test_a_pair_costs_no_more_than_64_bytes() {
	items := [mk_int(1), mk_int(2)]
	mut keep := []Node{cap: 4096}
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. 4096 {
		keep << mk_array_inline(items)
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'a collection ran inside the witness'
	per := (after - before) / 4096
	assert per <= 64, 'a pair costs ${per} bytes (bar: no more than CPython\'s 64 B 2-tuple)'
	assert keep[4095].array_len() == 2
}

fn test_an_inline_array_is_its_items_alone() {
	for n in [1, 2, 3, array_inline_max] {
		items := ia_items(n, 'v')
		p := mk_array_inline(items)
		assert p.is_array_node()
		assert p.array_is_inline(), 'n=${n}: not held inline'
		its := p.array_items()
		assert its.len == n && p.array_len() == n
		assert u64(its.data) != u64(items.data), 'the caller buffer is aliased'
		assert u64(its.data) == u64(p.array_id()), 'n=${n}: the items are not the block the node names'
		ref := mk_array_node(ArrayNode{ items: items })
		assert cx_emit_node_str(p, true) == cx_emit_node_str(ref, true), 'n=${n}: ${cx_emit_node_str(p, true)} vs ${cx_emit_node_str(ref, true)}'
		assert p.flags & node_flag_propagated == ref.flags & node_flag_propagated
	}
}

fn test_array_node_of_an_inline_array_reads_the_same_items() {
	p := mk_array_inline(ia_items(3, 'r'))
	an := p.array_node()
	assert an.items.len == 3
	assert u64(an.items.data) == u64(p.array_items().data), 'the view copies the items'
	for i, it in an.items {
		assert it.scalar_value().string_value() == 'r-${i}'
	}
	// one array, one name: every copy of the node answers the same address
	q := p
	assert p.array_id() == q.array_id()
	assert p.array_id() != mk_array_inline(ia_items(3, 'r')).array_id()
}

fn test_a_push_on_the_view_leaves_the_array_as_it_was() {
	p := mk_array_inline(ia_items(2, 'a'))
	mut an := p.array_node()
	an.items << mk_string('a-2')
	assert an.items.len == 3
	assert p.array_len() == 2
	assert p.array_items()[1].scalar_value().string_value() == 'a-1'
}

fn test_the_flags_carry_the_items_flags() {
	e := mk_element(Element{ name: 'err', items: [mk_string('x')] })
	items := [mk_string('a'), e]
	p := mk_array_inline(items)
	assert p.flags & node_flag_has_err != 0
	// a container of inline arrays ORs the propagated bits only
	outer := mk_array_node(ArrayNode{ items: [p] })
	assert outer.flags == mk_array_node(ArrayNode{ items: [mk_array_node(ArrayNode{ items: items })] }).flags
	assert !outer.array_is_inline()
}

fn test_no_items_or_many_items_is_mk_array_node() {
	e0 := mk_array_inline([]Node{})
	assert !e0.array_is_inline() && e0.array_len() == 0
	many := ia_items(array_inline_max + 1, 'm')
	em := mk_array_inline(many)
	assert !em.array_is_inline()
	assert em.array_items().data == many.data
	// the readers answer a plain array as before
	assert em.array_len() == array_inline_max + 1
	assert em.array_id() == voidptr(em.array_node())
}

fn test_inline_arrays_survive_collections() {
	mut keep := []Node{}
	for r in 0 .. 20000 {
		kids := [mk_array_inline([mk_string('c${r}')]), mk_array_inline([mk_string('${r}.5'),
			mk_string('x')])]
		keep << mk_array_inline(kids)
		if r % 5000 == 0 {
			gc_collect()
		}
	}
	gc_collect()
	for r, k in keep {
		its := k.array_items()
		assert its.len == 2
		assert its[0].array_items()[0].scalar_value().string_value() == 'c${r}'
		assert its[1].array_items()[0].scalar_value().string_value() == '${r}.5'
		assert its[1].array_node().items[1].scalar_value().string_value() == 'x'
	}
}

// a tree of pairs, the shape of binary-trees: built bottom-up, walked by items
fn ia_tree(d int) Node {
	if d == 0 {
		return mk_array_node(ArrayNode{})
	}
	return mk_array_inline([ia_tree(d - 1), ia_tree(d - 1)])
}

fn ia_check(n Node) int {
	its := n.array_items()
	if its.len == 2 {
		return 1 + ia_check(its[0]) + ia_check(its[1])
	}
	return 1
}

fn test_a_tree_of_pairs_is_walked_without_allocating() {
	t := ia_tree(14)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	n := ia_check(t)
	after := gc_heap_usage().bytes_since_gc
	assert n == (1 << 15) - 1
	assert gc_cycles() == c0
	assert after - before < 4096, 'walking ${n} nodes allocated ${after - before} bytes'
}

fn ia_worker(t Node) int {
	return ia_check(t)
}

fn test_threads_read_one_tree_of_pairs() {
	t := ia_tree(12)
	mut ths := []thread int{}
	for _ in 0 .. 6 {
		ths << spawn ia_worker(t)
	}
	for th in ths {
		assert th.wait() == (1 << 13) - 1
	}
}
