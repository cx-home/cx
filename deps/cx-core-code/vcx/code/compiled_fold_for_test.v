module code

import time

// compiled_fold_for_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28], cx interpreted 3.36x Python 3.12). Every
// k=3 tally answers [$combine …]: {checksum: [$sum [?for [in $t $tallies] [yield
// $t.checksum]]], most: [$max [?for [in $t $tallies] [yield $t.most]]]}, and every
// combine call is a fresh run, so each comprehension grew a new yield buffer
// (the run's buffer table, then the buffer), and the builtin read a view element
// through its argument array: ~280 B a comprehension, ~1,200 B a k=3 tally
// with its tally's own comprehension (perf-297d probe 11-26, x86 CX_NATIVE=0:
// about half of the ~530 B fannkuch-redux still allocated a permutation after
// lever 4). Lever 5: a compiled [$sum]/[$max]/[$min] of a comprehension runs it
// into the thread's spare yield buffer and folds plain ints on the stack; any
// other item answers what the builtin answers over the yields, as before.

fn cff_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('[?def walk ', '[?def walk${u} ').replace('[\$walk ', '[\$walk${u} ').replace('[?def comb ',
		'[?def comb${u} ').replace('[\$comb ', '[\$comb${u} ').replace('[?def run ', '[?def run${u} ').replace('[\$run ',
		'[\$run${u} ')
}

fn cff_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', cff_u(prog), 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space()
}

// cff_no_at drops an err answer's at='…' position (the def's text and the
// walker's text differ)
fn cff_no_at(s string) string {
	i := s.index(" at='") or { return s }
	j := s.index_after("'", i + 5) or { return s }
	return s[..i] + s[j + 1..]
}

// a source of plain ints: a literal list of same-shape records is a shaped
// record list, whose [\$sum] the fused column lane answers (sum_column) first
const cff_lib = '[?def comb (\$xs \$i)\n' +
	'  [+ [\$sum [?for [in \$x \$xs] [yield [+ \$x \$i]]]]\n' +
	'     [- [\$max [?for [in \$x \$xs] [yield \$x]]] [\$min [?for [in \$x \$xs] [yield \$x]]]]]]\n' +
	'[?def walk (\$ts \$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$comb \$ts \$i]]]]]]]\n'

fn cff_alloc(n int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cff_u(cff_lib + '[\$walk (1, -2, 3) ${n}]')
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space(), gc_thread_allocated() - a0
}

// what walk answers: each step (1 + i) + (-2 + i) + (3 + i) + (3 - -2)
fn cff_want(n int) string {
	mut s := i64(0)
	for i in 0 .. n {
		s += 7 + 3 * i64(i)
	}
	return '${s}'
}

fn test_a_fold_of_a_comprehension_in_a_fresh_run_allocates_nothing() {
	if compiled_off_skip(@FN) {
		return
	}
	// the issue's cell runs CX_NATIVE=0: native code answers no call here
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	cff_alloc(10)
	small, a_small := cff_alloc(1000)
	big, a_big := cff_alloc(101_000)
	assert small == cff_want(1000), small
	assert big == cff_want(101_000), big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	// the three folds' buffers, views and argument arrays were 865 B a call
	// (x86) on the tree; what stays is ~18 B a [\$sum]/[\$max]/[\$min] site
	// a run, the cost every builtin call site pays in a fresh def run
	// ([\$abs \$i] alone reads 32 B a call; perf-297e probe 11-26, arm64
	// CX_NATIVE=0: 54 B a call here) — not the comprehension's
	assert extra < 96 * 100_000, '100,000 more calls allocated ${extra} B more (${extra / 100_000} B a call, bound 96): each comprehension made its buffer and the builtin its view'
}

fn test_a_fold_of_a_comprehension_answers_as_the_walker() {
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	for body in [
		'[\$sum [?for [in \$t \$xs] [yield \$t]]]',
		'[\$max [?for [in \$t \$xs] [yield \$t]]]',
		'[\$min [?for [in \$t \$xs] [yield \$t]]]',
		'[\$max [?for [in \$t \$xs] [yield [* \$t 2]]]]',
		'[\$sum [?for [in \$t \$xs] [where [> \$t 1]] [yield \$t]]]',
		'[\$sum [?for [in \$t \$xs] [yield (\$t, \$t)]]]',
		'[\$max [?for [in \$t \$xs] [yield ()]]]',
	] {
		for xs in ['(1, 2, 3)', '(3, -7, 3)', '(1, 2.5, 3)', '()', '(7)', '("a", "b")', '(1, "b")', '(null, 2)',
			'(9223372036854775807, 1)', '((1, 2), 3)'] {
			mine := cff_eval('[?def run (\$xs) [?let [= \$v ${body}] \$v]]\n[\$run ${xs}]')
			walker := cff_eval('[?let [= \$xs ${xs}] ${body}]')
			assert cff_no_at(mine) == cff_no_at(walker), '${body} over ${xs}: ${mine} vs the walker ${walker}'
		}
	}
}

// [par 4] workers each fold in their own spare buffer
fn test_folds_under_par_answer_as_one_thread() {
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	prog := cff_lib + '[\$sum [?map [\$range 1 64] [using [?fn (\$i) [\$comb (\$i, 1) \$i]]] [par 4]]]'
	mut want := i64(0)
	for i in 1 .. 65 {
		hi := if i > 1 { i } else { 1 }
		lo := if i < 1 { i } else { 1 }
		want += i64(i + i) + i64(1 + i) + i64(hi - lo)
	}
	assert cff_eval(prog) == '${want}'
}
