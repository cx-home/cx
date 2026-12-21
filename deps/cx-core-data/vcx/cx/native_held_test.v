module cx

import strings

// native_held_test.v — the native-held node (cx-private#1934 lever 8b;
// cxdm.md §2.10, ast.md §NativeHeld): a value another runtime holds stands in
// a binding as a Node of kind NativeHeld; it is forced once, by the holder's
// materialiser, and answers its memo after that; its release reaches the
// holder once; the general emitters render the value it stands for.

// a holder for the tests: counts its materialisations and releases, and
// answers [tree [leaf 1] [leaf 2]] as the held value.
struct TestHolder {
mut:
	forced   int
	released int
}

fn held_tree() Node {
	return mk_element(Element{
		name:  'tree'
		items: [mk_element(Element{ name: 'leaf', items: [mk_int(1)] }),
			mk_element(Element{ name: 'leaf', items: [mk_int(2)] })]
	})
}

fn holder_force(h voidptr) Node {
	mut th := unsafe { &TestHolder(h) }
	th.forced++
	return held_tree()
}

fn holder_release(h voidptr) {
	mut th := unsafe { &TestHolder(h) }
	th.released++
}

fn held_node(th &TestHolder) Node {
	return mk_native_held(new_native_held('tree', voidptr(th), holder_force, holder_release))
}

fn test_a_held_node_reports_its_kind_and_the_type_it_signs_with() {
	th := &TestHolder{}
	n := held_node(th)
	assert n.kind() == .native_held
	assert n.kind().name() == 'NativeHeld'
	assert n.is_native_held()
	assert !n.is_element(), 'a held node is not the element it stands for until it is forced'
	assert n.native_held().type_name == 'tree'
	assert !n.native_held().forced
	assert th.forced == 0, 'building the node materialises nothing'
}

fn test_force_materialises_once_and_answers_the_memo_after() {
	th := &TestHolder{}
	n := held_node(th)
	v1 := n.force_held()
	assert th.forced == 1
	assert v1.is_element()
	assert v1.element().name == 'tree'
	assert v1.element().items.len == 2
	v2 := n.force_held()
	assert th.forced == 1, 'the second read answers the memo, the holder is not asked again'
	assert v2.element().name == 'tree'
	assert n.native_held().forced
	assert n.native_held().memo.is_element()
}

fn test_release_reaches_the_holder_once_and_keeps_the_memo() {
	th := &TestHolder{}
	n := held_node(th)
	_ := n.force_held()
	mut h := n.native_held_mut()
	h.release()
	h.release()
	assert th.released == 1, 'a release is given back once'
	assert n.native_held().released
	assert n.force_held().element().name == 'tree', 'the memo outlives the release'
}

fn test_a_holder_with_nothing_to_release_is_fine() {
	th := &TestHolder{}
	n := mk_native_held(new_native_held('tree', voidptr(th), holder_force, unsafe { nil }))
	mut h := n.native_held_mut()
	h.release()
	assert h.released
	assert th.released == 0
}

fn test_the_emitters_render_the_value_it_stands_for() {
	th := &TestHolder{}
	n := held_node(th)
	want := held_tree()
	mut b1 := strings.new_builder(64)
	mut b2 := strings.new_builder(64)
	cx_emit_node(n, 0, true, mut b1)
	cx_emit_node(want, 0, true, mut b2)
	assert b1.str() == b2.str()
	assert json_node(n) == json_node(want)
	mut x1 := strings.new_builder(64)
	mut x2 := strings.new_builder(64)
	emit_xml_node(n, 0, false, mut x1)
	emit_xml_node(want, 0, false, mut x2)
	assert x1.str() == x2.str()
	assert fmt_tree_image(n) == fmt_tree_image(want)
	assert th.forced == 1, 'four emitters, one materialisation'
}
