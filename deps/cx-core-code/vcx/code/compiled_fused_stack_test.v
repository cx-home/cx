module code

// compiled_fused_stack_test.v — https://github.com/cx-home/cx-examples/issues/249
// (mandelbrot 16000 under [par 28], cx interpreted vs Python 3.12: peak
// 35.2 MB against 13.4 MB, bar 1.05). A + / - with a written product operand
// (`[+ [* 8 $j] $k]`, mandelbrot's pixel index, one a pixel) runs
// exec_nary_fused: its operands, their pending factors and the float lanes
// were heap arrays built per operation, and the product's own operands
// another — ~200 B an operation (examples-249i probe, interpreted
// CX_NATIVE=0, 11-27), 256 million at the official size. They now sit in
// fixed arrays on the stack, as exec_nary's operands do (cx-private#1836);
// the answers are the same bits. Graded over a control (the same comprehension
// with no product operand), whose own yield buffer is ~24 B an item.

fn cfst_alloc(prog string) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

// a comprehension of N items folded by [$sum]; its yield is the expression E over
// the item $k and the outer value $j
fn cfst_prog(e string, n int) string {
	return '[?def f (\$j \$n) [\$sum [?for [in \$k [\$range 1 \$n]] [yield ${e}]]]]\n[\$f 3 ${n}]'
}

fn cfst_per_item(e string) (string, string, f64) {
	small, a1 := cfst_alloc(cfst_prog(e, 1000))
	big, a2 := cfst_alloc(cfst_prog(e, 101_000))
	return small, big, f64(i64(a2) - i64(a1)) / 100_000.0
}

// the comprehension's own cost an item (its yield buffer, ~24 B at 100,000 items) is
// the control's: an operation over the same item with no product operand
fn cfst_control() f64 {
	_, _, c := cfst_per_item('[+ \$j \$k]')
	return c
}

fn test_a_sum_with_a_product_operand_allocates_nothing_an_operation() {
	if compiled_off_skip(@FN) {
		return
	}
	ctl := cfst_control()
	for e in ['[+ [* 8 \$j] \$k]', '[- [* \$k \$k] \$j 1]', '[+ \$j [* 2 \$k 3]]',
		'[+ [* 2.0e0 \$k] 0.5e0]', '[- [* 0.5e0 \$k] [* \$j 0.25e0]]'] {
		_, _, per := cfst_per_item(e)
		assert per - ctl < 8.0, '${e}: ${per:.1f} B an item (the control ${ctl:.1f})'
	}
}

fn test_the_answers_are_the_fold_answers() {
	// ints: the checked i64 fold; floats: the fused fold (one rounding a
	// product written as an operand), as before
	got, _ := cfst_alloc(cfst_prog('[+ [* 8 \$j] \$k]', 1000))
	assert got == '524500', got // 24 x 1000 + 500500
	got2, _ := cfst_alloc(cfst_prog('[- [* \$k \$k] \$j 1]', 100))
	assert got2 == '337950', got2 // 338350 - 400
	got3, _ := cfst_alloc(cfst_prog('[+ \$j [* 2 \$k 3]]', 100))
	assert got3 == '30600', got3 // 300 + 6 x 5050
	got4, _ := cfst_alloc(cfst_prog('[+ [* 2.0e0 \$k] 0.5e0]', 4))
	assert got4 == '2.2e1', got4
	got5, _ := cfst_alloc('[?def g (\$a \$b \$c) [+ [* \$a \$b] \$c]]\n[\$g 0.1e0 0.2e0 0.3e0]')
	want5, _ := cfst_alloc('[+ [* 0.1e0 0.2e0] 0.3e0]')
	assert got5 == want5, '${got5} vs ${want5}'
}

fn test_an_int_power_allocates_nothing_a_call() {
	if compiled_off_skip(@FN) {
		return
	}
	// mandelbrot's [$pow 2 [- 7 $k]] (one a set pixel): the exact int power
	// answered on the call, without the builtin's argument array
	ctl := cfst_control()
	_, _, per := cfst_per_item('[\$pow 2 [% \$k 8]]')
	assert per - ctl < 8.0, '${per:.1f} B a call (the control ${ctl:.1f})'
	got, _ := cfst_alloc(cfst_prog('[\$pow 2 [% \$k 8]]', 1000))
	assert got == '31875', got // 125 cycles of 1 + 2 + … + 128
	// past int64, a float, a negative exponent: the builtin's answers, as before
	big, _ := cfst_alloc('[?def p (\$a \$b) [\$pow \$a \$b]]\n[\$p 2 70]')
	want_big, _ := cfst_alloc('[\$pow 2 70]')
	assert big == want_big, '${big} vs ${want_big}'
	fl, _ := cfst_alloc('[?def p (\$a \$b) [\$pow \$a \$b]]\n[\$p 2.0e0 3]')
	want_fl, _ := cfst_alloc('[\$pow 2.0e0 3]')
	assert fl == want_fl, '${fl} vs ${want_fl}'
	neg, _ := cfst_alloc('[?def p (\$a \$b) [\$pow \$a \$b]]\n[\$p 2 -1]')
	want_neg, _ := cfst_alloc('[\$pow 2 -1]')
	assert neg == want_neg, '${neg} vs ${want_neg}'
}
