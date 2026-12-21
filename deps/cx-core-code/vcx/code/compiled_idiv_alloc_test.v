module code

import time

// compiled_idiv_alloc_test.v — https://github.com/cx-home/cx-examples/issues/249
// (spectral-norm 5500 interpreted: peak 71.8 MB against Python 3.12's 15.6 MB,
// bar "peak memory within 5 %"). The program's matrix entry
//   [?def a ($i $j) [?let [= $ij [+ $i $j]] [/ 1.0e0 [+ [$idiv [* [- $ij 1] [- $ij 2]] 2] $i]]]]
// runs 605,000,000 times at 5500, and every [$idiv a b] of a compiled def made
// the builtin's two-item argument array: 56 B a call of 81 B an inner item
// (interp-tier-j's probe sn.cx, box-2 11-27: mode a 80.7 B an item; allocator
// sample 234 of 251 under CRun.exec_idiv). Under [par] those bytes are the
// collector's headroom on every worker thread — the peak. Two ints with a
// divisor other than 0 and -1 answer in the def's own frame, as [% a b] does;
// every other pair takes the builtin as before.

fn cia_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	g_native_try_off = true
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_native_try_off = false
	return got.trim_space()
}

fn cia_alloc(n int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	prog := '[?def tri${u} (\$i \$j) [?let [= \$ij [+ \$i \$j]] [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]\n' +
		'[?def calls${u} (\$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$tri${u} \$i 3]]]]]]]\n' +
		'[\$calls${u} ${n}]'
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

fn cia_want(n int) string {
	mut s := i64(0)
	for i in 0 .. n {
		s += (i64(i) + 2) * (i64(i) + 1) / 2 + i64(i)
	}
	return s.str()
}

fn test_an_idiv_of_two_ints_in_a_compiled_def_makes_no_argument_array() {
	if compiled_off_skip(@FN) {
		return
	}
	cia_alloc(10)
	small, a_small := cia_alloc(1000)
	big, a_big := cia_alloc(101_000)
	assert small == cia_want(1000), small
	assert big == cia_want(101_000), big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	assert extra < 256 * 1024, '100,000 more calls allocated ${extra} B more (${extra / 100_000} B a call): [\$idiv a b] made its argument array'
}

// the answers are the builtin's, pair by pair: truncation toward zero for either
// sign, a divisor of -1, the one quotient past int64, a zero divisor's refusal,
// a float operand, a decimal — through a compiled def run often enough to be
// compiled, and the same from the top level
fn test_the_idiv_answers_are_the_builtins() {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	d := '[?def q${u} (\$a \$b) [\$idiv \$a \$b]]\n'
	rep := fn [u, d] (a string, b string) string {
		return cia_eval(d +
			'[?let [= \$xs [?for-array [in \$k [\$range 1 6]] [yield [\$q${u} ${a} ${b}]]]] [\$nth \$xs 6]]')
	}
	for pair in [['7', '2'], ['-7', '2'], ['7', '-2'], ['-7', '-2'], ['0', '5'], ['5', '-1'],
		['9223372036854775807', '2'], ['-9223372036854775807', '3'], ['7.5e0', '2'], ['7', '2.0e0'],
		['7.5', '2']] {
		top := cia_eval('[\$idiv ${pair[0]} ${pair[1]}]')
		assert rep(pair[0], pair[1]) == top, 'idiv ${pair[0]} ${pair[1]}: def ${rep(pair[0],
			pair[1])} top ${top}'
	}
	assert rep('7', '2') == '3'
	assert rep('-7', '2') == '-3'
	assert rep('7', '-2') == '-3'
	assert rep('5', '-1') == '-5'
	// a zero divisor and MIN ÷ -1 refuse as the builtin does
	z := rep('7', '0')
	assert z.contains('CXER0101') || z.contains('division by zero'), z
	m := rep('[- -9223372036854775807 1]', '-1')
	assert m.contains('CXER3000'), m
	assert cia_eval('[\$idiv [- -9223372036854775807 1] -1]').contains('CXER3000')
}
