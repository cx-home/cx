module code

import cx

// for_comp_shape_share_test.v — https://github.com/cx-home/cx-core-code/issues/443
// (DESIGN-443 S3b). A walked [?for] gathers its yields in one array, and
// for_comp_shape built the value's items by pushing each of them into a second one,
// grown from nothing: a copy of the whole list, its growth the allocation that
// brings a collection into a walk of 12,000 impure calls. A sequence yield's value
// now takes the gathered array itself; only a list with an empty sequence in it (an
// absence, which contributes no item) is copied, from the first one on.

fn fcs_items(n int) []cx.Node {
	mut xs := []cx.Node{}
	for i in 0 .. n {
		xs << cx.mk_int(i)
	}
	return xs
}

fn fcs_comp() cx.ProgramForComp {
	return cx.ProgramForComp{
		yield: cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
			name: 'fcs'
		}))
		yield_form: .sequence
		outer_form: .sequence
	}
}

fn fcs_empty() cx.Node {
	return cx.mk_element(cx.Element{
		name: seq_marker_name
	})
}

// RED before: the 8,000 items copied, 16 B a node and the growth to them
fn test_a_sequence_yield_answers_the_gathered_list_itself() {
	fc := fcs_comp()
	fcs_items(8)
	results := fcs_items(8000)
	a0 := gc_thread_allocated()
	v := for_comp_shape(fc, results) or { panic(err) }
	bytes := gc_thread_allocated() - a0
	el := v.element()
	assert el.items.len == 8000
	assert el.items[0].int_value() == 0 && el.items[7999].int_value() == 7999
	assert bytes < 4096, 'shaping 8,000 items allocated ${bytes} B: the gathered list was copied'
}

fn test_an_empty_sequence_contributes_no_item() {
	fc := fcs_comp()
	for at in [[0], [3], [9], [0, 1, 5, 9], [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]] {
		mut results := fcs_items(10)
		mut want := []i64{}
		for i in 0 .. 10 {
			if i in at {
				results[i] = fcs_empty()
			} else {
				want << i
			}
		}
		v := for_comp_shape(fc, results) or { panic(err) }
		assert v.element().items.map(it.int_value()) == want, 'empty at ${at}'
		assert results.len == 10
	}
}

// a list that is a window of another array is copied: the value's items are its own
fn test_a_slice_is_copied() {
	fc := fcs_comp()
	all := fcs_items(10)
	v := for_comp_shape(fc, all[2..5]) or { panic(err) }
	assert v.element().items.map(it.int_value()) == [i64(2), 3, 4]
	assert v.element().items.data != unsafe { voidptr(&u8(all.data) + 2 * sizeof(cx.Node)) }
}

fn test_the_programs_readings() {
	for src, want in {
		'[\$count [?to-sequence [?for [in \$i [\$range 1 5]] [yield [?if [= \$i 3] [then ()] [else \$i]]]]]]': '4'
		'[?to-sequence [?for [in \$i [\$range 1 5]] [take 3] [yield \$i]]]':                                    '(1, 2, 3)'
		'[?to-sequence [?for [in \$i [\$range 1 5]] [drop 3] [yield (\$i, \$i)]]]':                            '((4, 4), (5, 5))'
	} {
		got := eval_code('', src, 'cx') or { 'ERR ${err.msg()}' }
		assert got.trim_space() == want, src
	}
}
