module code

import cx
import os

// build_slot_names_test.v — cx-private#2049 (the conformance corpus under the
// native tier, graded through `cx build`): OUT links a stdlib slot only when
// the closure scan (source_native_families) names one of the slot's families,
// and a slot that is not linked answers nothing (CXER0136). A name a slot's
// dispatcher answers must therefore link that slot when a program calls it —
// a bare name (`$sort`, `$keys`, `$contains`) as well as a `$fam-` one. The
// corpus's 2,503 program cases built with `cx build` found sixteen OUT answers
// unlike the walker's; `[$sort (2, 1)]` alone answered "no callable sort".

fn slot_probe_names() []string {
	t := os.read_file(os.join_path(@VMODROOT, '..', 'conformance', 'code.cxd')) or { panic(err) }
	mut names := map[string]bool{}
	mut i := 0
	for {
		at := t.index_after('\$', i) or { break }
		mut j := at + 1
		for j < t.len && ((t[j] >= `a` && t[j] <= `z`) || (t[j] >= `0` && t[j] <= `9`) || t[j] == `-`) {
			j++
		}
		n := t[at + 1..j]
		// a call names a callable: a letter first, no `-` at either end
		if n.len > 0 && n[0] >= `a` && n[0] <= `z` && !n.ends_with('-') {
			names[n] = true
		}
		i = if j > at { j } else { at + 1 }
	}
	mut out := names.keys()
	out.sort()
	return out
}

fn test_a_name_a_slot_answers_links_that_slot() {
	names := slot_probe_names()
	assert names.len > 500, '${names.len} names'
	code_slots_init()
	caps_apply_spec('') or { assert false, err.msg() }
	defer {
		caps_set_empty()
	}
	s1 := cx.mk_string('x')
	m := cx.mk_map_node(cx.MapNode{
		es: [cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_int(2))]
	})
	seq := cx.mk_sequence_node(cx.SequenceNode{
		items: [cx.mk_int(2), cx.mk_int(1)]
	})
	probes := [[seq], [m], [seq, m], [seq, s1], [s1, s1, s1]]
	mut missed := []string{}
	for n in names {
		linked := code_slots_needed(source_native_families('[\$${n} \$x]'))
		for i, s in code_slots {
			if s.always || !g_code_slot_on[i] || s.name in linked {
				continue
			}
			for p in probes {
				clear_operand_fault()
				if _ := g_code_slot_fns[i](n, p) {
					missed << '\$${n} is answered by slot ${s.name}, which [\$${n} …] does not link'
					break
				}
				if _ := operand_fault_err(n, p) {
					missed << '\$${n} is claimed by slot ${s.name}, which [\$${n} …] does not link'
					break
				}
			}
		}
	}
	assert missed.len == 0, missed.join('\n')
}

fn test_a_bare_sort_and_keys_link_their_slots() {
	assert 'similar' in code_slots_needed(source_native_families('[\$sort (2, 1)]'))
	assert 'csv' in code_slots_needed(source_native_families('[?str "{[\$count [\$keys {a: 1}]]}"]'))
	assert 'similar' in code_slots_needed(source_native_families('[\$f *[\$sort (2, 1)]]'))
}

// cx-core-code#268: a bare `$name` links a slot only when that slot's
// dispatcher answers the name. A variable or parameter spelled like a slot's
// family (`$re`, `$log`, `$path`, `$time`) names no native: the closure scan
// linked the slot all the same, so cx-stdlib/math's `($re::any $im::any)`
// linked the re slot and RE2 into every executable importing it. Every family
// of every slot is put to each slot its bare `$name` links; a linked slot
// that neither answers nor claims it under any probe is an over-count, and a
// slot that answers it but is not linked by it would refuse it in OUT.
fn test_a_bare_name_links_only_the_slots_that_answer_it() {
	code_slots_init()
	caps_apply_spec('') or { assert false, err.msg() }
	defer {
		caps_set_empty()
	}
	s1 := cx.mk_string('x')
	m := cx.mk_map_node(cx.MapNode{
		es: [cx.mk_entry('a', cx.mk_int(1)), cx.mk_entry('b', cx.mk_int(2))]
	})
	seq := cx.mk_sequence_node(cx.SequenceNode{
		items: [cx.mk_int(2), cx.mk_int(1)]
	})
	probes := [[]cx.Node{}, [seq], [m], [seq, m], [seq, s1], [s1], [s1, s1], [s1, s1, s1]]
	mut fams := map[string]bool{}
	for s in code_slots {
		for f in s.families {
			fams[f] = true
		}
	}
	mut keys := fams.keys()
	keys.sort()
	mut over := []string{}
	for n in keys {
		linked := code_slots_needed(source_native_families('[?let [= \$${n} 1] \$${n}]'))
		for i, s in code_slots {
			if s.always || !g_code_slot_on[i] {
				continue
			}
			mut answers := false
			for p in probes {
				clear_operand_fault()
				if _ := g_code_slot_fns[i](n, p) {
					answers = true
					break
				}
				if _ := operand_fault_err(n, p) {
					answers = true
					break
				}
			}
			// a bare name one dispatcher answers (`similar`'s `validate`) also
			// links a slot whose `-` family is spelled the same (`validate`'s
			// `validate-…`): the scan names families, not slots
			if s.name in linked && !answers && n !in code_slot_bare_names {
				over << 'a bare \$${n} links slot ${s.name}, which answers no ${n}'
			}
			if s.name !in linked && answers {
				over << 'slot ${s.name} answers a bare \$${n}, which does not link it'
			}
		}
	}
	clear_operand_fault()
	assert over.len == 0, over.join('\n')
}
