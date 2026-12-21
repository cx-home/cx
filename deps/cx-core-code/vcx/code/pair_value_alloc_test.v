module code

import os
import time

// pair_value_alloc_test.v — https://github.com/cx-home/cx-core-data/issues/99 (bar: "a
// two-element array value costs no more memory than CPython's 2-tuple (64 B)"), the
// blocker of binary-trees' peak row of https://github.com/cx-home/cx-examples/issues/249
// ("time within 2 % and peak memory within 5 %" of Python, cx interpreted).
// binary-trees builds a tree of pairs bottom-up, `[[$tree $d], [$tree $d]]`, and
// counts its nodes by matching each against `[$left, $right]`. A pair the evaluator
// built was an ArrayNode (a 32 B V array header) and a buffer of two 24 B nodes: 80 B
// and more, 1.37x Python's stretch tree before any collector headroom.
//
// The count is deterministic: the same program over a tree of depth 10 and of depth
// 14, the thread's allocated bytes compared — what one more pair costs to build and
// to check, everything the evaluator allocates for it included.
//
// The arm is the interpreted one (CX_NATIVE=0, the row's): with the native backend on,
// a def that turns hot inside the measured run has its C source generated on the
// measuring thread, and those bytes are the build's, not the pairs' (145 B a pair read
// in a parallel run of the module's tests, 48 alone). CX_NATIVE is read once at
// start-up, so the test runs itself again with it set.

// pva_u names the program's defs afresh for this run (as compiled_call_alloc_test's
// cca_u): a def an earlier process ran natively turns native at its first call.
fn pva_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('tree', 'tree${u}').replace('check', 'check${u}')
}

fn pva_alloc(depth int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := pva_u('[?def tree (\$depth)\n' + '  [?if [= \$depth 0]\n' + '    [then []]\n' +
		'    [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]\n' +
		'[?def check (\$node)\n' + '  [?match \$node\n' +
		'    [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]]\n' +
		'    [else 1]]]\n' + '[\$check [\$tree ${depth}]]')
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space(), gc_thread_allocated() - a0
}

fn test_a_pair_of_a_tree_costs_no_more_than_64_bytes() {
	if compiled_off_skip(@FN) {
		return
	}
	if os.getenv('CX_NATIVE') != '0' {
		res := os.execute('CX_NATIVE=0 ${os.quoted_path(os.executable())}')
		assert res.exit_code == 0, 'the interpreted run of this test failed:\n${res.output}'
		return
	}
	// one warm-up: the first eval's own one-time allocations (module loads, tables)
	pva_alloc(4)
	small, a_small := pva_alloc(10)
	big, a_big := pva_alloc(14)
	assert small == '${(1 << 11) - 1}', small
	assert big == '${(1 << 15) - 1}', big
	pairs := u64((1 << 14) - (1 << 10))
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	per := extra / pairs
	println('a pair of the tree: ${per} B (${extra} B for ${pairs} more pairs)')
	assert per <= 64, 'a pair of the tree costs ${per} B to build and check (${extra} B for ${pairs} more pairs; bar: no more than CPython\'s 64 B 2-tuple)'
}

// a small array is its items alone, and reads as any array does
fn pva_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space()
}

fn test_small_arrays_read_as_arrays() {
	lib := "[?lib 'cx-stdlib/array' as=array]\n"
	assert pva_eval(lib + '[?let [= \$p [1, 2]] [\$array:size \$p]]') == '2'
	assert pva_eval(lib + '[?let [= \$p [1, [2, 3]]] [\$array:get [\$array:get \$p 2] 1]]') == '2'
	assert pva_eval('[?let [= \$p [1, 2]] [= \$p [1, 2]]]') == 'true'
	assert pva_eval('[?let [= \$p [1, 2]] [= \$p [1, 3]]]') == 'false'
	// an append answers a new array and leaves the pair as it was
	assert pva_eval(lib +
		'[?let [= \$p [1, 2]] [= \$q [\$array:append \$p 3]] [+ [\$array:size \$p] [\$array:size \$q]]]') == '5'
	assert pva_eval(lib + '[?let [= \$p [3, 1, 2]] [\$array:reverse \$p]]') == pva_eval('[2, 1, 3]')
	assert pva_eval('[?match [7, 8] [case [\$a, \$b] [+ \$a \$b]] [else 0]]') == '15'
	// either side of the inline limit
	assert pva_eval(lib +
		'[?let [= \$p [1, 2, 3, 4, 5, 6, 7, 8]] [= \$q [1, 2, 3, 4, 5, 6, 7, 8, 9]] [+ [\$array:get \$p 8] [\$array:get \$q 9] [\$array:size \$p] [\$array:size \$q]]]') == '34'
	assert pva_eval('[1, [2, 3], []]') == '[1, [2, 3], []]'
}
