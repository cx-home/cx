module code

import time

// compiled_sum_stream_test.v — https://github.com/cx-home/cx-examples/issues/249
// (spectral-norm 5500 interpreted: peak 71.8 MB against Python 3.12's 15.6 MB,
// bar "peak memory within 5 %"). Each row of the program's product is
//   [$sum [?for [in ($j, $uj) [?enumerate $u]] [yield [* [$a $i $j] $uj]]]]
// over 5,500 floats, 110,000 rows a run. fold_for ran the comprehension into a
// yield buffer and handed the builtin a view of it; a buffer past 256 items is
// kept by no thread, so every row made a new one: 24 B an inner item
// (interp-tier-j's probe sn.cx, box-2 11-27: mode nocall 24.0 B an item, the
// allocator's samples under CRun.for_step from CRun.fold_for). A $sum whose
// first yield is a plain int or a float adds its yields as they are made and
// holds none; any other first yield takes the buffer as before, and a later
// yield of another kind (or an int sum past int64) runs the comprehension
// again in the caller's lane — the builtin's answer either way.

fn css_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	g_native_try_off = true
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_native_try_off = false
	return got.trim_space()
}

fn css_alloc(rows int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	prog := '[?def row${u} (\$u \$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [/ 1.0e0 [+ \$i \$j]] \$uj]]]]]\n' +
		'[?def rows${u} (\$u \$n) [?loop [= \$i 0] [= \$s 0.0e0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$row${u} \$u [+ \$i 1]]]]]]]]\n' +
		'[?let [= \$u [?for-array [in \$k [\$range 1 2000]] [yield 1.0e0]]] [> [\$rows${u} \$u ${rows}] 0.0e0]]'
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

fn test_a_sum_of_float_yields_holds_no_yield() {
	if compiled_off_skip(@FN) {
		return
	}
	css_alloc(2)
	small, a_small := css_alloc(10)
	big, a_big := css_alloc(110)
	assert small == 'true', small
	assert big == 'true', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	// 100 more rows of 2,000 items: the buffers were 4,800,000 B
	assert extra < 256 * 1024, '100 more rows of 2,000 items allocated ${extra} B more (${extra / 200_000} B an item): the row sum held its yields'
}

fn css_code(s string) string {
	i := s.index('CXER') or { return '' }
	return s[i..if i + 8 <= s.len { i + 8 } else { s.len }]
}

// the answer is the builtin's over the same items, kind by kind and in either
// order: ints, floats, an int among floats and a float among ints, a decimal, a
// decimal with a float (the builtin's refusal), a numeric string, a nested
// sequence, the negative zero, an int sum past int64 (the builtin's refusal),
// no item at all
fn test_the_sum_of_a_comprehension_is_the_builtins() {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	d := '[?def s${u} (\$xs) [\$sum [?for [in \$x \$xs] [yield \$x]]]]\n' +
		'[?def t${u} (\$xs) [\$sum [?for [in \$x \$xs] [yield [* \$x 1]]]]]\n'
	for xs in ['(1, 2, 3)', '(1.5e0, 2.25e0, -4.0e0)', '(1.5e0, 2, 3.5e0)', '(1, 2, 3.5e0)',
		'(1, 2.5e0, 3)', '(0.1e0, 0.2e0, 0.3e0, 0.4e0, 0.5e0, 0.6e0, 0.7e0)', '(1.5, 2.5)',
		'(1.5, 2.5e0)', '(2.5e0, 1.5)', '(1, 2.5)', '(1, "2", 3)', '(1.0e0, "2", 3)', '(1, (2, 3), 4)',
		'(1.0e0, (2, 3), 4)', '(-0.0e0, -0.0e0)', '(9223372036854775807, 1)',
		'(9223372036854775807, 1, -5)', '(-9223372036854775807, -1, -1)', '(1.0e308, 1.0e308)',
		'()'] {
		top := css_eval('[\$sum ${xs}]')
		for name in ['s', 't'] {
			if name == 't' && (xs.contains('"') || xs.contains(', (')) {
				// [* x 1] of a string or a sequence is its own refusal
				continue
			}
			got := css_eval(d +
				'[?let [= \$r [?for-array [in \$k [\$range 1 6]] [yield [\$${name}${u} ${xs}]]]] [\$nth \$r 6]]')
			same := got == top || (css_code(top) != '' && css_code(got) == css_code(top))
			assert same, 'sum over ${xs} (${name}): def ${got} top ${top}'
		}
	}
	// the float lane adds left to right from 0.0, as the builtin does
	assert css_eval(d + '[\$s${u} (0.1e0, 0.2e0, 0.3e0)]') == css_eval('[+ [+ [+ 0.0e0 0.1e0] 0.2e0] 0.3e0]')
}

// a sum inside a sum's yield, and a comprehension that is not a sum inside it:
// each fold adds its own yields only
fn test_nested_sums_add_their_own_yields() {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	d := '[?def inner${u} (\$xs \$k) [\$sum [?for [in \$x \$xs] [yield [* \$x \$k]]]]]\n' +
		'[?def outer${u} (\$xs) [\$sum [?for [in \$k \$xs] [yield [+ [\$inner${u} \$xs \$k] [\$sum [?for [in \$y \$xs] [yield [+ \$y \$k]]]]]]]]]\n' +
		'[?def cnt${u} (\$xs) [\$sum [?for [in \$k \$xs] [yield [\$count [?for-array [in \$y \$xs] [yield [* \$y \$k]]]]]]]]\n'
	// inner(k) = 6k, the yield's own sum = 6 + 3k: sum over k of 9k + 6 = 54 + 18
	assert css_eval(d + '[\$outer${u} (1, 2, 3)]') == '72'
	assert css_eval(d + '[\$outer${u} (1.0e0, 2.0e0, 3.0e0)]') == css_eval('[+ 0.0e0 72.0e0]')
	assert css_eval(d + '[\$cnt${u} (1, 2, 3)]') == '9'
}
