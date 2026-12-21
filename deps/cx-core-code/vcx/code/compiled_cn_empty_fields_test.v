module code

// compiled_cn_empty_fields_test.v — https://github.com/cx-home/cx-core-code/issues/425
// (lever 2 step A, design-core422b DESIGN 14:08 ET 12-12): the compiled world
// kept ~2 MB more live on flow saga 300 once DESIGN-413 admitted ~128 more
// defs, and a tree node (CN) is 424 B with nine array fields that are nearly
// always empty. Under vgc an empty array literal takes a 16 B block of its
// own, so each node held up to nine more blocks. An empty array field of a CN,
// CFor (steps) or CForStep (slots) starts from one shared empty array of its type:
// a cap-0 array is never written in place, its first push makes its own
// buffer.
//   a — two fresh nodes share each empty field's data (one block for all)
//   b — the guard: 10,000 trees that push into every mutable such field (CN's;
//       CFor / CForStep fields are set at construction only) never
//       write the shared array, and a node made after them still starts empty

fn test_a_fresh_nodes_share_their_empty_array_fields() {
	x := cn_new()
	y := cn_new()
	assert x.kids.len == 0 && x.kids.cap == 0
	assert voidptr(x.kids.data) == voidptr(y.kids.data), 'kids: a block a node'
	assert voidptr(x.slots.data) == voidptr(y.slots.data), 'slots: a block a node'
	assert voidptr(x.steps.data) == voidptr(y.steps.data), 'steps: a block a node'
	// the six array fields step B moved to the cold record (CNCold) keep step
	// A's shared arrays in each record a node makes
	xc := &CNCold{}
	yc := &CNCold{}
	assert voidptr(xc.keys.data) == voidptr(yc.keys.data), 'keys: a block a cold record'
	assert voidptr(xc.kinds.data) == voidptr(yc.kinds.data), 'kinds: a block a cold record'
	assert voidptr(xc.asts.data) == voidptr(yc.asts.data), 'asts: a block a cold record'
	assert voidptr(xc.pslots.data) == voidptr(yc.pslots.data), 'pslots: a block a cold record'
	assert voidptr(xc.arms.data) == voidptr(yc.arms.data), 'arms: a block a cold record'
	assert voidptr(xc.nest_slots.data) == voidptr(yc.nest_slots.data), 'nest_slots: a block a cold record'
	f := &CFor{}
	g := &CFor{}
	assert voidptr(f.steps.data) == voidptr(g.steps.data), 'CFor steps: a block a comprehension'
	s := CForStep{}
	t := CForStep{}
	assert voidptr(s.slots.data) == voidptr(t.slots.data), 'CForStep slots: a block a step'
}

fn test_b_pushes_never_write_the_shared_empty_arrays() {
	for i in 0 .. 10000 {
		mut n := cn_new()
		n.kids << cn_new()
		n.slots << i
		n.cold().pslots << i
		n.cold().nest_slots << i
		n.cold().keys << 'k'
		n.cold().kinds << 'v'
		assert n.slots.len == 1 && n.slots[0] == i
		assert n.kids[0].kids.len == 0
	}
	fresh := cn_new()
	assert fresh.kids.len == 0 && fresh.slots.len == 0 && fresh.c.keys.len == 0
		&& fresh.c.arms.len == 0 && fresh.c.pslots.len == 0 && fresh.c.nest_slots.len == 0
	assert fresh.kids.cap == 0 && fresh.slots.cap == 0 && fresh.c.keys.cap == 0
	st := CForStep{}
	assert st.slots.len == 0
}
