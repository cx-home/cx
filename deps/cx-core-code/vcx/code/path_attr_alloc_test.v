module code

import cx

// path_attr_alloc_test.v — cx-home/cx-core-code#399 (P2 path steps,
// DESIGN-399): a terminal attribute step (`$x@a`, `$x/row@a`) cloned the
// focus element's whole attribute array (array_clone_to_depth, 680 B on the
// bus kit's records) only to read it, and built a `[a value]` element around
// the one value it then unwrapped.

fn pa_steps(names []string, attr string) []cx.ProgramPathStep {
	mut out := []cx.ProgramPathStep{}
	for n in names {
		out << cx.ProgramPathStep{
			kind: .child
			name: n
		}
	}
	out << cx.ProgramPathStep{
		kind: .attr
		name: attr
	}
	return out
}

fn pa_rec(n int) cx.Node {
	mut attrs := []cx.Attribute{}
	for i in 0 .. n {
		attrs << cx.new_attribute('a${i}', cx.sv_string('v${i}'), cx.AttributeMeta{})
	}
	return cx.mk_element(cx.Element{
		name:  'rec'
		attrs: attrs
	})
}

fn test_an_attribute_read_answers_as_before() {
	mut env := new_env()
	rec := pa_rec(10)
	got := walk_binding_path_seq(rec, pa_steps([], 'a3'), mut env, true) or { panic('walk') }
	assert got.str() == cx.mk_string('v3').str(), got.str()
	none_hit := walk_binding_path_seq(rec, pa_steps([], 'zz'), mut env, true) or { panic('walk') }
	assert none_hit.is_element() && none_hit.element().items.len == 0
	rows := cx.mk_element(cx.Element{
		name:  'rows'
		items: [
			cx.mk_element(cx.Element{
				name:  'row'
				attrs: [cx.new_attribute('x', cx.sv_string('1'), cx.AttributeMeta{})]
			}),
			cx.mk_element(cx.Element{
				name:  'row'
				attrs: [cx.new_attribute('x', cx.sv_string('2'), cx.AttributeMeta{})]
			}),
		]
	})
	both := walk_binding_path_seq(rows, pa_steps(['row'], 'x'), mut env, true) or { panic('walk') }
	assert both.is_element()
	be := both.element()
	assert be.items.len == 2
	assert be.items[0].element().name == 'x' && be.items[1].element().name == 'x'
}

fn test_an_attribute_read_of_a_ten_attribute_record_allocates_at_most_128_bytes() {
	mut env := new_env()
	rec := pa_rec(10)
	st := pa_steps([], 'a7')
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut k := 0
	for _ in 0 .. n {
		v := walk_binding_path_seq(rec, st, mut env, true) or { panic('walk') }
		if !v.is_element() {
			k++
		}
	}
	after := gc_heap_usage().bytes_since_gc
	assert k == n
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per <= 128, 'an attribute read allocated ${per} B (bar 128 B)'
}

// `$r/row@a7` — a child step then the attribute — took the focus walk: a
// focus list a step, an ancestor array a focus, the attribute array's clone.
fn test_a_child_then_attribute_read_allocates_at_most_96_bytes() {
	mut env := new_env()
	r := cx.mk_element(cx.Element{
		name:  'r'
		items: [pa_rec(10)]
	})
	st := pa_steps(['rec'], 'a7')
	got := apply_value_path_probe(r, st, mut env)
	assert got.str() == cx.mk_string('v7').str(), got.str()
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		apply_value_path_probe(r, st, mut env)
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per <= 96, 'a child-then-attribute read allocated ${per} B (bar 96 B)'
}

// apply_value_path_probe is the binding path's own entry: the fast chain,
// else the walk.
fn apply_value_path_probe(root cx.Node, st []cx.ProgramPathStep, mut env MatchEnv) cx.Node {
	return child_chain_fast(root, st, true) or {
		walk_binding_path_seq(root, st, mut env, true) or { panic('walk') }
	}
}

// Wherever the fast chain answers a child-then-attribute path, it answers
// what the walk answers.
fn test_the_attribute_chain_answers_as_the_walk() {
	mut env := new_env()
	one := cx.mk_element(cx.Element{
		name:  'r'
		items: [pa_rec(3)]
	})
	two := cx.mk_element(cx.Element{
		name:  'r'
		items: [pa_rec(3), pa_rec(2)]
	})
	deep := cx.mk_element(cx.Element{
		name:  'd'
		items: [one]
	})
	for root in [one, two, deep, pa_rec(4)] {
		for st in [pa_steps(['rec'], 'a1'), pa_steps(['rec'], 'a2'),
			pa_steps(['rec'], 'zz'), pa_steps(['r', 'rec'], 'a0'),
			pa_steps([], 'a1'), pa_steps(['nope'], 'a1')] {
			want := walk_binding_path_seq(root, st, mut env, true) or { panic('walk') }
			if got := child_chain_fast(root, st, true) {
				assert got.str() == want.str(), '${st.len} ${got.str()} vs ${want.str()}'
			}
		}
	}
}

// cx-core-code#399 P4 (DESIGN-399): a descendant step (`$d//k`) cloned the ancestor
// chain at every element it entered, then pushed onto the clone (a clone and a
// regrow, two buffers a level), and cloned it again for every match; a child step
// cloned and regrew it for each matched sibling. An ancestor chain is never written
// once built, so a match shares it and a level extends it in one exact buffer.
fn pa_tree() cx.Node {
	mut groups := []cx.Node{}
	for g in 0 .. 4 {
		mut ks := []cx.Node{}
		for i in 0 .. 3 {
			ks << cx.mk_element(cx.Element{
				name:  'k'
				items: [cx.mk_int(g * 3 + i)]
			})
		}
		groups << cx.mk_element(cx.Element{
			name:  'g'
			items: ks
		})
	}
	return cx.mk_element(cx.Element{
		name:  'r'
		items: groups
	})
}

fn pa_desc_bytes(steps []cx.ProgramPathStep, want int) u64 {
	return pa_walk_bytes(pa_tree(), steps, want)
}

fn pa_walk_bytes(tree cx.Node, steps []cx.ProgramPathStep, want int) u64 {
	mut env := new_env()
	first := walk_binding_path_seq(tree, steps, mut env, true) or { panic('walk') }
	assert first.is_element() && first.element().items.len == want, first.str()
	n := 100
	gc_collect()
	c0 := gc_cycles()
	a0 := gc_total_allocated()
	for _ in 0 .. n {
		walk_binding_path_seq(tree, steps, mut env, true) or { panic('walk') }
	}
	grown := gc_total_allocated() - a0
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	return grown / u64(n)
}

fn test_a_descendant_step_shares_its_ancestor_chains() {
	per := pa_desc_bytes([cx.ProgramPathStep{
		kind: .descendant
		name: 'k'
	}], 12)
	eprintln('path_attr_alloc: \$r//k over 4 x 3 = ${per} B a walk')
	assert per <= 1500, '\$r//k allocated ${per} B a walk (bar 1,500 B; 5,532 before)'
}

fn test_a_child_step_over_sibling_matches_shares_one_chain() {
	per := pa_desc_bytes([cx.ProgramPathStep{
		kind: .child
		name: 'g'
	}], 4)
	eprintln('path_attr_alloc: \$r/g over 4 = ${per} B a walk')
	assert per <= 700, '\$r/g allocated ${per} B a walk (bar 700 B; 1,215 before)'
}

// a node-set root (a sequence of the four `g`s): its member list was copied, and
// the one-root focus list built and thrown away, on every walk
fn test_a_step_over_a_node_set_root_reads_its_members_in_place() {
	groups := pa_tree().element().items
	root := cx.mk_element(cx.Element{
		name:  ''
		items: groups
	})
	per := pa_walk_bytes(root, [cx.ProgramPathStep{
		kind: .child
		name: 'k'
	}], 12)
	eprintln('path_attr_alloc: (g g g g)/k = ${per} B a walk')
	assert per <= 2100, '(g g g g)/k allocated ${per} B a walk (bar 2,100 B; 4,965 before)'
}

// cx-core-code#399 P4: only a parent step reads a focus's ancestor chain, so a path
// with no parent step to come builds none — $r//k pays its 12 matches and the result,
// not a chain for each level — and a path with one still finds the parents.
fn test_a_path_with_no_parent_step_builds_no_ancestor_chains() {
	per := pa_desc_bytes([cx.ProgramPathStep{
		kind: .descendant
		name: 'k'
	}], 12)
	eprintln('path_attr_alloc: \$r//k without chains = ${per} B a walk')
	assert per <= 1250, '\$r//k allocated ${per} B a walk (bar 1,250 B; 1,428 with chains)'
	mut env := new_env()
	up := walk_binding_path_seq(pa_tree(), [
		cx.ProgramPathStep{
			kind: .descendant
			name: 'k'
		},
		cx.ProgramPathStep{
			kind: .parent
			name: '..'
		},
	], mut env, true) or { panic('walk') }
	assert up.is_element(), up.str()
	mut gs := 0
	for it in up.element().items {
		if it.is_element() && it.element_head().name == 'g' {
			gs++
		}
	}
	assert gs >= 4, '\$r//k/.. found ${gs} g parents: ${up.str()}'
}
