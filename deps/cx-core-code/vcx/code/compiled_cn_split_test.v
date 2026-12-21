module code

import cx

// compiled_cn_split_test.v — https://github.com/cx-home/cx-core-code/issues/425
// (step B of DESIGN-425, design-core425a 12-13; layout A of the kind census,
// issuecomment-7669704487, with fr kept in the node, NOTE 04:35 ET 12-13):
// a tree node (CN) was 528 B, a 576 B vgc block, and flow saga 300 keeps
// 4,905 of them (2.83 MB). 58 % of the nodes have no children, and the fields
// only rare kinds use (map literals, matches, nested units, native bodies,
// kernel sites) move to one cold record a node makes when it first writes one.
//   a — the size row: sizeof(CN) at most 256 B (one vgc size class)
fn test_a_cn_fits_the_256_byte_class() {
	eprintln('[cn-split sizeof CN ${sizeof(CN)} CNCold ${sizeof(CNCold)}]')
	assert sizeof(CN) <= 256, 'sizeof(CN) ${sizeof(CN)} B: over the 256 B class'
}

//   b — a fresh node reads every cold field's empty value off the one shared
//       record (cn_no_cold): no block of its own
//   c — the guard: 10,000 nodes that write every cold field through cold()
//       never write the shared record, and a node made after them still
//       reads the defaults (ru_s -1, nil pointers, empty arrays, ks clear)
//   d — a compiled def: a slot read, a literal or an operator makes no
//       record, a map literal (map_ / wlit) makes one
fn test_b_a_fresh_node_reads_the_shared_cold_record() {
	x := cn_new()
	y := cn_new()
	assert voidptr(x.c) == voidptr(cn_no_cold) && voidptr(y.c) == voidptr(cn_no_cold)
	assert x.c.keys.len == 0 && x.c.kinds.len == 0 && x.c.asts.len == 0 && x.c.arms.len == 0
		&& x.c.pslots.len == 0 && x.c.nest_slots.len == 0
	assert isnil(x.c.fbody) && isnil(x.c.alt) && isnil(x.c.ru) && isnil(x.c.klet)
		&& isnil(x.c.jsl_memo) && isnil(x.c.nest_cd) && isnil(x.c.ks.kern)
	assert x.c.ru_s == -1 && !x.c.ks.no && x.c.ks.seen == 0
}

fn cn_split_cold_clear(c &CNCold) bool {
	return c.keys.len == 0 && c.kinds.len == 0 && c.asts.len == 0 && c.arms.len == 0
		&& c.pslots.len == 0 && c.nest_slots.len == 0 && c.keys.cap == 0 && isnil(c.fbody)
		&& isnil(c.alt) && isnil(c.ru) && isnil(c.klet) && isnil(c.jsl_memo) && isnil(c.nest_cd)
		&& isnil(c.ks.kern) && c.ru_s == -1 && !c.ks.no && c.ks.seen == 0 && c.ks.builds == 0
}

fn test_c_writes_never_reach_the_shared_cold_record() {
	for i in 0 .. 10000 {
		mut n := cn_new()
		n.cold().keys << 'k'
		n.cold().kinds << 'v'
		n.cold().asts << cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
			name: 'x'
		}))
		n.cold().arms << CArm{
			pat: cx.ProgramNode(cx.program_binding(cx.ProgramBindingFields{
				name: 'x'
			}))
		}
		n.cold().pslots << i
		n.cold().nest_slots << i
		n.cold().fbody = cn_new()
		n.cold().alt = cn_new()
		n.cold().ru = &CRu{}
		n.cold().ru_s = i
		n.cold().klet = &FjLet{}
		n.cold().jsl_memo = &JslMemo{}
		n.cold().ks.no = true
		n.cold().ks.seen = 3
		assert voidptr(n.c) != voidptr(cn_no_cold)
		assert n.c.keys.len == 1 && n.c.pslots[0] == i && n.c.ru_s == i && n.c.ks.no
	}
	assert cn_split_cold_clear(cn_no_cold), 'a write reached the shared cold record'
	fresh := cn_new()
	assert voidptr(fresh.c) == voidptr(cn_no_cold) && cn_split_cold_clear(fresh.c)
}

fn cn_split_walk(n &CN, mut out []&CN) {
	if isnil(n) {
		return
	}
	out << n
	for k in n.kids {
		cn_split_walk(k, mut out)
	}
}

fn test_d_only_rare_kinds_make_a_record_when_a_def_compiles() {
	p := cx.parse_program('[?let [= \$m {a: \$x, b: 2}] [= \$n [+ \$x 1]] [+ \$n \$m.a]]') or {
		panic('parse failed: ${err}')
	}
	mut ds := &Scope{}
	cd := compile_def(['x'], []ParamSpec{}, p.body, ds)
	assert !isnil(cd) && !isnil(cd.root), 'the body did not compile'
	mut all := []&CN{}
	cn_split_walk(cd.root, mut all)
	mut own := map[string]int{}
	mut on_shared := map[string]int{}
	for n in all {
		if voidptr(n.c) == voidptr(cn_no_cold) {
			on_shared['${n.k}']++
		} else {
			own['${n.k}']++
		}
	}
	assert own['local'] == 0 && own['lit'] == 0 && own['op'] == 0, 'own ${own} shared ${on_shared}'
	assert on_shared['local'] > 0 && on_shared['lit'] > 0, 'own ${own} shared ${on_shared}'
	assert own['wlit'] + own['map_'] >= 1, 'the map literal made no record: own ${own} shared ${on_shared}'
	assert cn_split_cold_clear(cn_no_cold)
}

//   e — a kernel site of a kind that never lowers (only map_, op, call_d and
//       let_ do) is refused by cn_ks_no from its first ask, with no record
//       made, and a comprehension over a fold whose yield is such a node is
//       not of for_fold_shape (design-core425a 05:02 ET 12-13); a yield that
//       may lower keeps the shape until its ks.no is marked
fn test_e_a_site_that_never_lowers_is_refused_by_its_kind() {
	mut loc := cn_new()
	loc.k = .local
	mut op := cn_new()
	op.k = .op
	assert cn_ks_no(loc) && !cn_ks_no(op)
	assert voidptr(loc.c) == voidptr(cn_no_cold) && voidptr(op.c) == voidptr(cn_no_cold)
	mut red := cn_new()
	red.k = .reduce
	for y in [loc, op] {
		f := &CFor{
			steps: [CForStep{
				kind:  .gen
				expr:  red
				slots: [0]
			}]
			yield: y
			yform: .sequence
			oform: .array
		}
		assert for_fold_shape(f) == (y.k == .op), 'for_fold_shape over a ${y.k} yield'
	}
	op.cold().ks.no = true
	assert cn_ks_no(op)
	assert cn_split_cold_clear(cn_no_cold)
}
