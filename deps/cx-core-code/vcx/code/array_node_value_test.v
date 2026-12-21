module code

import cx

// array_node_value_test.v — cx-examples#249 (binary-trees' compact array value,
// the owner's ruling (a) of 11-12): an array literal evaluates to the data model's
// array kind, cx.ArrayNode (`.array_node`, items only), not a whole cx.Element named
// `__cx_arr__` (name, attrs, items, meta and table on every pair and every empty
// leaf). Held as an Element, a binary-trees tree costs 161 bytes of live heap a leaf
// on box-1's train 102 build (prof-046 in conformance/stdlib/prof.cxd guards the
// figure); the readers that answer for both shapes are graded by array-rep-001..004
// in conformance/stdlib/array.cxd.

fn arr_eval(src string) cx.Node {
	mut env := new_env()
	p := cx.parse_program(src) or { panic('parse failed: ${err}') }
	return eval(p.body, mut env) or { panic('eval failed: ${err}') }
}

fn arr_kinds(n cx.Node) string {
	if n.is_array_node() {
		mut ks := []string{}
		for it in n.array_node().items {
			ks << arr_kinds(it)
		}
		return '[' + ks.join(',') + ']'
	}
	if n.is_element() {
		return 'element:' + n.element().name
	}
	return n.nkind.str()
}

fn test_an_array_literal_is_an_array_node() {
	r := arr_eval('[[], [[], []]]')
	assert arr_kinds(r) == '[[],[[],[]]]', 'got ${arr_kinds(r)}'
}

fn test_an_array_built_inside_a_def_is_an_array_node() {
	// binary-trees builds its pairs in a def body, through the compiled path
	src := "[?def tree (\$d) [?if [= \$d 0] [then []] [else [?let [= \$e [- \$d 1]] [[\$tree \$e], [\$tree \$e]]]]]]\n" +
		'[\$tree 2]'
	r := arr_eval(src)
	assert arr_kinds(r) == '[[[],[]],[[],[]]]', 'got ${arr_kinds(r)}'
}

fn test_empty_arrays_share_one_value() {
	// a leaf costs nothing: every `[]` the evaluator builds is the one empty array
	r := arr_eval('[[], []]')
	assert r.is_array_node(), 'got ${arr_kinds(r)}'
	items := r.array_node().items
	assert items.len == 2
	assert items[0].is_array_node() && items[1].is_array_node(), 'got ${arr_kinds(r)}'
	assert voidptr(items[0].array_node()) == voidptr(items[1].array_node()), 'two empty arrays, two allocations'
}

fn test_an_err_item_sets_the_has_err_bit_of_every_array_above_it() {
	src := "[?lib 'cx-stdlib/array' as=array]\n" + '[1, [[\$array:get [1] 5]]]'
	mut env := new_env()
	p := cx.parse_program(src) or { panic('parse failed: ${err}') }
	// the refusal rides as an [err] item (gap-149); the boundary that refuses is the caller's
	r := eval(p.body, mut env) or { panic('eval refused instead of carrying the err item: ${err}') }
	assert r.is_array_node(), 'got ${arr_kinds(r)}'
	assert r.flags & cx.node_flag_has_err != 0, 'the outer array lost the has-err bit'
	inner := r.array_node().items[1]
	assert inner.is_array_node() && inner.flags & cx.node_flag_has_err != 0, 'the inner array lost the has-err bit'
}

fn test_a_union_of_arrays_is_an_array_node() {
	// cx pivots' [$union-all A B] and [$union A B] (cx-core-code#264) answer the rows as an
	// array: the compact value, as an array literal is
	r := arr_eval('[\$union-all [{v: 1}, {v: 2}] [{v: 3}]]')
	assert r.is_array_node() && r.array_node().items.len == 3, 'got ${arr_kinds(r)}'
	u := arr_eval('[\$union [{v: 1}, {v: 1}] [{v: 2}]]')
	assert u.is_array_node(), 'got ${arr_kinds(u)}'
}
