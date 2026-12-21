module code

import time

// compiled_arg_spare_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28], cx interpreted 3.36x Python 3.12 on levers
// 1-3a). Every k=2 tally runs [$flips $p] and [$flips [$rotate $p 2 1]]: the
// rotation made a new 12-item array per two permutations, and under 28 threads
// the allocations are where mutators park for the collector's stop (perf-297c
// profile 11-26: 18.6k samples under the rotations' mk_array_packed). Lever 4b:
// (1) a pure fused join answers in a dead block of the thread's spare table when
// one fits (no one holds a spare); (2) a fresh join answer passed straight as
// the argument of a def whose body is a reuse [?loop] over it, breaking with a
// number, is dead when the call returns: the caller puts it back in the table.
// So a k=2 leaf of the game's shape makes no array once the thread has two spares.
// The leaf is the game's: a one-parameter flips def ([$flips [$rotate $p 2 1]]).
// A two-parameter call whose first argument is a two-argument call
// ([$spin [$rp $a 2] 3]) takes the join-find-all-text lane first (n.jfat,
// cn_join_fat_shape) and its miss costs ~106 B a call on its own (perf-297d,
// x86 CX_NATIVE=0, 11-26) — a cost of that lane, not of the rotation's block.

fn cas_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('[?def rp ', '[?def rp${u} ').replace('[\$rp ', '[\$rp${u} ').replace('[?def spin ',
		'[?def spin${u} ').replace('[\$spin ', '[\$spin${u} ').replace('[?def flips ', '[?def flips${u} ').replace('[\$flips ', '[\$flips${u} ').replace('[?def leaf ', '[?def leaf${u} ').replace('[\$leaf ',
		'[\$leaf${u} ').replace('[?def calls ', '[?def calls${u} ').replace('[\$calls ', '[\$calls${u} ').replace('[?def rec ',
		'[?def rec${u} ').replace('[\$rec ', '[\$rec${u} ').replace('[?def keep ', '[?def keep${u} ').replace('[\$keep ',
		'[\$keep${u} ').replace('[?def keep2 ', '[?def keep2${u} ').replace('[\$keep2 ', '[\$keep2${u} ')
}

const cas_lib = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def rp (\$p \$len)\n' +
	'  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def spin (\$p \$n)\n' +
	'  [?loop [= \$p \$p] [= \$i 0]\n' +
	'    [?if [= \$i \$n] [then [break [\$array:get \$p 1]]] [else [continue [\$rp \$p 12] [+ \$i 1]]]]]]\n' +
	'[?def flips (\$p)\n' +
	'  [?loop [= \$p \$p] [= \$i 0]\n' +
	'    [?if [= \$i 3] [then [break [\$array:get \$p 1]]] [else [continue [\$rp \$p 12] [+ \$i 1]]]]]]\n' +
	'[?def leaf (\$a) [+ [\$flips \$a] [\$flips [\$rp \$a 2]]]]\n'

fn cas_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	g_native_try_off = true
	got := eval_code('', cas_u(prog), 'cx') or { 'ERR ${err.msg()}' }
	g_native_try_off = false
	return got.trim_space()
}

fn cas_alloc(n int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cas_u(cas_lib + '[?def calls (\$a \$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$leaf \$a]]]]]]]\n' +
		'[\$calls [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] ${n}]')
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

fn test_a_rotation_passed_to_a_flips_loop_makes_no_array() {
	if compiled_off_skip(@FN) {
		return
	}
	cas_alloc(10)
	small, a_small := cas_alloc(1000)
	big, a_big := cas_alloc(101_000)
	// [0..11] reversed thrice leaves 11 first; [1, 0, 2..11] reversed thrice too
	assert small == '22000', small
	assert big == '2222000', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	assert extra < 256 * 1024, '100,000 more leaves allocated ${extra} B more (${extra / 100_000} B a leaf): the rotation made a new array'
}

// the spare and the owned argument are never values anyone holds
fn test_an_argument_anyone_holds_is_never_reused() {
	for prog, want in {
		// a bound rotation, read after the call
		'[?let [= \$a [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]] [= \$r [\$rp \$a 2]] [= \$s [\$spin \$r 3]] (\$s, \$r)]':                     '(11, [1, 0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])'
		// answers made before stay as they were while blocks go round
		'[?let [= \$a [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]] [= \$x [\$rp \$a 2]] [= \$s [\$spin [\$rp \$a 3] 3]] [= \$y [\$rp \$a 4]] [= \$t [\$spin [\$rp \$a 5] 2]] [= \$z [\$rp \$a 6]] (\$x, \$s, \$y, \$t, \$z)]': '([1, 0, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11], 11, [3, 2, 1, 0, 4, 5, 6, 7, 8, 9, 10, 11], 4, [5, 4, 3, 2, 1, 0, 6, 7, 8, 9, 10, 11])'
		// a loop that answers its array keeps the argument's
		'[?def spin2 (\$p) [?loop [= \$p \$p] [= \$i 0] [?if [= \$i 3] [then [break \$p]] [else [continue [\$rp \$p 2] [+ \$i 1]]]]]]\n[?let [= \$a [0, 1, 2]] [= \$x [\$spin2 [\$rp \$a 3]]] [= \$y [\$rp \$a 2]] (\$x, \$y)]': '([1, 2, 0], [1, 0, 2])'
		// many leaves, and [par 4] workers
		'[\$sum [?for [in \$i [\$range 1 50]] [yield [\$leaf [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]]]]]':                               '1100'
		'[\$sum [?map [\$range 1 64] [using [?fn (\$i) [\$spin [\$rp [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] [+ 1 [% \$i 11]]] [% \$i 4]]]] [par 4]]]': '${cas_par_want()}'
	} {
		got := cas_eval(cas_lib + prog)
		assert got == want, '${prog}: ${got}'
	}
}

// what [$spin [$rp [0..11] (1 + i % 11)] (i % 4)] answers, summed over i in 1..64
fn cas_par_want() i64 {
	mut s := i64(0)
	for i in 1 .. 65 {
		mut p := []int{len: 12, init: index}
		l := 1 + i % 11
		mut q := p[..l].reverse()
		q << p[l..]
		p = q.clone()
		for _ in 0 .. i % 4 {
			p = p.reverse()
		}
		s += p[0]
	}
	return s
}

// https://github.com/cx-home/cx-core-code/issues/297 (perf-297g, 11-26): every
// tally above the leaves runs [$tally [$rotate $p $k $d] [- $k 1]] — a fresh
// 12-item rotation per call that nothing holds once tally answers its
// {checksum, most} (~230 B a permutation on core main; under [par 28] the row
// is allocation-throughput bound: the same instructions cost 4.1x the CPU at
// 550 B a permutation, 1.7x at 390). A pure def that answers a number or a
// shaped record of numbers leaves the owned argument dead: the caller puts it
// back in the thread's spare table and the next rotation is written there.
const cas_rec = '[?def rec (\$p) {a: [\$array:get \$p 1], n: [\$count \$p]}]\n'

fn cas_rec_alloc(body string, n int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cas_u(cas_lib + cas_rec + '[?def calls (\$a \$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s ' +
		body + ']]]]]]\n[\$calls [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] ${n}]')
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

fn cas_rec_extra(body string) u64 {
	cas_rec_alloc(body, 10)
	s, a_small := cas_rec_alloc(body, 1000)
	b, a_big := cas_rec_alloc(body, 101_000)
	assert !s.starts_with('ERR') && !b.starts_with('ERR'), '${body}: ${s} ${b}'
	return if a_big > a_small { a_big - a_small } else { u64(0) }
}

fn test_a_rotation_passed_to_a_def_answering_a_record_of_numbers_makes_no_array() {
	if compiled_off_skip(@FN) {
		return
	}
	// the answer bound, then read: a field read of a call's answer ([\$rec …].n)
	// is a lane of its own that costs ~230 B a call whatever its argument
	plain := cas_rec_extra('[?let [= \$r [\$rec \$a]] \$r.n]')
	rot := cas_rec_extra('[?let [= \$r [\$rec [\$rp \$a 2]]] \$r.n]')
	more := if rot > plain { rot - plain } else { u64(0) }
	// the rotation is a 12-item array (~160 B and more a call when made)
	assert more < 32 * 100_000, 'a rotation passed to a def answering {a, n} cost ${more / 100_000} B a call more than the plain argument (${plain / 100_000} vs ${rot / 100_000}): the rotation made a new array'
}

// a def's answer that holds the argument (an array, a record or a sequence
// with it) keeps it: the blocks going round never reach a value anyone holds
fn test_an_argument_an_answer_holds_is_never_reused() {
	for prog, want in {
		'[?def keep (\$p) {p: \$p, n: 1}]\n[?let [= \$a [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]] [= \$x [\$keep [\$rp \$a 3]]] [= \$y [\$rec [\$rp \$a 2]]] [= \$z [\$rp \$a 5]] (\$x.p, \$y.a, \$z)]': '([2, 1, 0, 3, 4, 5, 6, 7, 8, 9, 10, 11], 1, [4, 3, 2, 1, 0, 5, 6, 7, 8, 9, 10, 11])'
		'[?def keep2 (\$p) (\$p, 1)]\n[?let [= \$a [0, 1, 2]] [= \$x [\$keep2 [\$rp \$a 3]]] [= \$y [\$rec [\$rp \$a 2]]] [= \$z [\$rp \$a 2]] (\$x, \$y.n, \$z)]':                                                     '(([2, 1, 0], 1), 3, [1, 0, 2])'
		'[?let [= \$a [0, 1, 2, 3]] [= \$r1 [\$rec [\$rp \$a 4]]] [= \$x [\$rp \$a 2]] [= \$r2 [\$rec [\$rp \$a 3]]] [= \$y [\$rp \$a 4]] (\$r1.a, \$x, \$r2.a, \$y)]':                                       '(3, [1, 0, 2, 3], 2, [3, 2, 1, 0])'
		'[\$sum [?map [\$range 1 64] [using [?fn (\$i) [\$rec [\$rp [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] [+ 1 [% \$i 11]]]].a]] [par 4]]]':                                                          '${cas_rec_par_want()}'
	} {
		got := cas_eval(cas_lib + cas_rec + prog)
		assert got == want, '${prog}: ${got}'
	}
}

// what [$rec [$rp [0..11] (1 + i % 11)]].a answers, summed over i in 1..64: the
// first item of the prefix of length 1 + i % 11 reversed = i % 11
fn cas_rec_par_want() i64 {
	mut s := i64(0)
	for i in 1 .. 65 {
		s += i % 11
	}
	return s
}
