module code

import time

// compiled_minmax_seq_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28], cx interpreted 3.36x Python 3.12 on levers
// 1-3a). Every k=2 tally answers {checksum: [- $even $odd], most: [$max ($even,
// $odd)]}: the compiled [$max] over a two-item sequence literal built the
// sequence (its items buffer and its element) and the builtin's argument array —
// three heap blocks per two permutations, and under 28 threads each block brings
// the collector's stop nearer (perf-297c profile, 11-26: 26k of 32k allocation
// samples parked in __ulock_wait). A compiled [$max (…)] / [$min (…)] over a
// short sequence literal whose items are plain ints answers the extreme on the
// stack; every other item (a float, a string, a null, an absence) answers what
// the builtin answers over the sequence, built from the items already evaluated.

fn cms_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('[?def walk ', '[?def walk${u} ').replace('[\$walk ', '[\$walk${u} ').replace('[?def run ',
		'[?def run${u} ').replace('[\$run ', '[\$run${u} ')
}

fn cms_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	got := eval_code('', cms_u(prog), 'cx') or { 'ERR ${err.msg()}' }
	return got.trim_space()
}

// cms_no_at drops an err answer's at='…' position
fn cms_no_at(s string) string {
	i := s.index(" at='") or { return s }
	j := s.index_after("'", i + 5) or { return s }
	return s[..i] + s[j + 1..]
}

fn cms_alloc(n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cms_u('[?def walk (\$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] ' +
		'[else [continue [+ \$i 1] [+ \$s [- [\$max (\$i, [- \$n \$i])] [\$min (\$i, 1)]]]]]]]]\n[\$walk ${n}]')
	r0 := compiled_def_runs()
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	alloc := gc_thread_allocated() - a0
	return got.trim_space(), alloc, compiled_def_runs() - r0
}

fn cms_want(n int) string {
	mut s := i64(0)
	for i in 0 .. n {
		mx := if i > n - i { i } else { n - i }
		mn := if i < 1 { i } else { 1 }
		s += i64(mx - mn)
	}
	return '${s}'
}

fn test_a_compiled_max_of_a_sequence_literal_of_ints_allocates_nothing() {
	if compiled_off_skip(@FN) {
		return
	}
	// the issue's cell runs CX_NATIVE=0: native code answers no call here
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	cms_alloc(10)
	small, a_small, _ := cms_alloc(1000)
	big, a_big, runs := cms_alloc(101_000)
	assert small == cms_want(1000), small
	assert big == cms_want(101_000), big
	assert runs >= 1, 'the loop did not run on the compiled tree'
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	// 100,000 more steps of two extremes each: the sequences alone are >= 9 MB
	assert extra < 128 * 1024, '100,000 more steps allocated ${extra} B more (${extra / 100_000} B a step): [\$max (…)] / [\$min (…)] built their sequences'
}

fn test_a_compiled_max_of_a_sequence_literal_answers_as_the_walker() {
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	for call in [
		'[\$max (\$a, \$b)] 3 7',
		'[\$min (\$a, \$b)] 3 7',
		'[\$max (\$a, \$b)] -5 -5',
		'[\$max (\$a, \$b, [+ \$a \$b])] 4 -9',
		'[\$min (\$b, \$a, 0)] 4 -9',
		'[\$max (\$a, \$b)] 3 2.5',
		'[\$min (\$a, \$b)] 3 2.5',
		'[\$max (\$a, \$b)] "a" "b"',
		'[\$min (\$a, \$b)] 1 "b"',
		'[\$max (\$a, \$b)] null 2',
		'[\$max (\$a, \$b)] null null',
		'[\$max (\$a, (\$b, 1))] 1 2',
		'[\$max (\$a)] 6 0',
	] {
		body, a, b := call.split(' ')[0..call.split(' ').len - 2].join(' '), call.split(' ')[call.split(' ').len - 2], call.split(' ').last()
		mine := cms_eval('[?def run (\$a \$b) [?let [= \$v ${body}] \$v]]\n[\$run ${a} ${b}]')
		walker := cms_eval('[?let [= \$a ${a}] [= \$b ${b}] ${body}]')
		// the two programs' texts differ: an err answer's at='line:col' names
		// each its own text's position, the rest is compared
		assert cms_no_at(mine) == cms_no_at(walker), '${call}: ${mine} vs the walker ${walker}'
	}
}
