module code

import cx

// native_tree_answer_test.v — cx-examples#249 (binary-trees' memory): a native
// tree answer read back as nested arrays (tree_from_native, and from_native's
// array arm) builds each array as the compiled tree's [] and [a, b] build it
// (performance_budget.md §6, "A native answer read back"): every empty array
// is the one shared empty array value (an array is immutable to the program;
// the compiled tree's `[]` literal is already one value), and no array names
// an attribute block of its own (crun_no_attrs). Before, every leaf of a
// binary-trees answer was a fresh element with fresh empty attrs and items
// blocks: a depth-21 tree read back held ~240 B per pair against the
// compiled tree's ~144 (cx run.cx 21's stretch tree: 730 MB native against
// 413 MB with the native tier off).

// nta_tree lays a perfect tree of `depth` out as the native code does — a
// header of two words (item count, data address) and the items' words — and
// keeps every block in `keep` while the test reads it.
fn nta_tree(depth int, mut keep [][]u64) u64 {
	mut hdr := []u64{len: 2}
	if depth == 0 {
		keep << hdr
		return u64(voidptr(hdr.data))
	}
	mut d := []u64{len: 2}
	d[0] = nta_tree(depth - 1, mut keep)
	d[1] = nta_tree(depth - 1, mut keep)
	hdr[0] = 2
	hdr[1] = u64(voidptr(d.data))
	keep << d
	keep << hdr
	return u64(voidptr(hdr.data))
}

// nta_walk counts the pairs and leaves of an answer and collects its leaves; an
// array reads back as the compact array value, items only (cx-examples#249)
fn nta_walk(n cx.Node, mut leaves []cx.Node) int {
	assert n.is_array_node(), 'an array read back is not the compact array value'
	items := n.array_node().items
	if items.len == 0 {
		leaves << n
		return 1
	}
	assert items.len == 2
	return 1 + nta_walk(items[0], mut leaves) + nta_walk(items[1], mut leaves)
}

fn test_a_native_tree_read_back_shares_one_empty_array_and_no_attrs_block() {
	mut keep := [][]u64{}
	root := nta_tree(6, mut keep)
	ni := NIn{}
	t := ni.tree_from_native(root)
	mut leaves := []cx.Node{}
	assert nta_walk(t, mut leaves) == 127 // 2^7 - 1 nodes, as [$check] counts them
	assert leaves.len == 64
	for l in leaves {
		assert l == leaves[0], 'every empty array of the answer is one value'
	}
	// and it is the value a second answer's leaves are: one per process
	t2 := ni.tree_from_native(nta_tree(1, mut keep))
	assert t2.array_node().items[0] == leaves[0]
	assert t2.array_node().items[1] == leaves[0]
	// the answer prints as the compiled tree's nested arrays
	assert nodes_equal(t2, mk_arr_value([mk_arr_value([]), mk_arr_value([])]))
}

fn test_a_native_array_answer_read_back_shares_the_empty_array_and_no_attrs_block() {
	mut keep := [][]u64{}
	ni := NIn{}
	ty := &NTy{
		k:     .arr
		array: true
		elem:  &NTy{
			k: .i64_
		}
	}
	empty := []u64{len: 2}
	keep << empty
	e := ni.from_native(u64(voidptr(empty.data)), ty)
	mut leaves := []cx.Node{}
	assert nta_walk(e, mut leaves) == 1
	t := ni.tree_from_native(nta_tree(0, mut keep))
	assert e == t, 'an empty array answer is the shared empty array'
	mut d := []u64{len: 3}
	d[0] = 1
	d[1] = 2
	d[2] = 3
	mut hdr := []u64{len: 2}
	hdr[0] = 3
	hdr[1] = u64(voidptr(d.data))
	keep << d
	keep << hdr
	a := ni.from_native(u64(voidptr(hdr.data)), ty)
	assert a.is_array_node(), 'an array read back is not the compact array value'
	a_items := a.array_node().items
	assert a_items.len == 3
	assert a_items[2].int_value() == 3
}
