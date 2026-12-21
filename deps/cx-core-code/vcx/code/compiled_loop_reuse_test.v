module code

import time

// compiled_loop_reuse_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28]: 13.4x Python's time and 22.5x its peak RSS).
// A worker's flip is a [?loop] that carries its permutation and rebinds it at every
// step to a def's answer, a join of slices of the old one
// (`[continue [$reversed-prefix $p [+ $first 1]] [+ $flips 1]]`). Each flip was one
// new heap block (fix 5's packed array): 3,750 M blocks at n=12, and under [par 28]
// the collector's per-thread headroom held 113-228 MB of them (marked 1-4 MB).
//
// The old permutation is dead once the def answers: the loop made it (its first
// value is the caller's and is never written), it sits in the loop's slot alone,
// every read of it is a native get, the call's own arguments, or a break, and the
// def's body is a join whose operands only read slots, literals, operators and
// $count. Then the join writes its answer in the old array's block
// (exec_cont_ru, exec_call_d_jsl). Any other shape makes a new array, as before.

fn clr_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('[?def rp ', '[?def rp${u} ').replace('[\$rp ', '[\$rp${u} ').replace('[?def spin ',
		'[?def spin${u} ').replace('[\$spin ', '[\$spin${u} ').replace('[?def hist ', '[?def hist${u} ').replace('[\$hist ',
		'[\$hist${u} ').replace('[?def alias ', '[?def alias${u} ').replace('[\$alias ', '[\$alias${u} ')
}

const clr_lib = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def rp (\$p \$len)\n' +
	'  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def spin (\$p \$n)\n' +
	'  [?loop [= \$p \$p] [= \$i 0]\n' +
	'    [?if [= \$i \$n] [then [break [\$array:get \$p 1]]] [else [continue [\$rp \$p 12] [+ \$i 1]]]]]]\n'

fn clr_run(prog string) (string, u64) {
	got, reused, _ := clr_run_e(prog)
	return got, reused
}

// clr_run_e also answers how many joins of slices the compiled tree ran: a box
// whose native code answers a def (x86-64's backend takes rp and spin; arm64's
// declines them) runs its loop natively, and the bound here is the compiled
// tree's (the issue's cell runs CX_NATIVE=0)
fn clr_run_e(prog string) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	g_jsl_reused = 0
	g_jsl_enters = 0
	g_jsl_probe = true
	got := eval_code('', clr_u(prog), 'cx') or { 'ERR ${err.msg()}' }
	g_jsl_probe = false
	return got.trim_space(), g_jsl_reused, g_jsl_enters
}

fn clr_alloc(n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := clr_u(clr_lib + '[\$spin [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] ${n}]')
	g_jsl_enters = 0
	g_jsl_probe = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_jsl_probe = false
	return got.trim_space(), a, g_jsl_enters
}

fn test_a_loop_carried_flip_allocates_nothing_per_step() {
	clr_alloc(10)
	small, a_small, _ := clr_alloc(1000)
	big, a_big, e_big := clr_alloc(101_000)
	// an even count of whole reversals leaves 0 first, an odd one 11
	assert small == '0', small
	assert big == '0', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	if e_big < 100_000 {
		// the loop ran natively (clr_run_e): its arrays are native code's
		println('compiled_loop_reuse_test: ${e_big} of 101,000 flips ran on the compiled tree on this box; the bound is the compiled tree\'s')
		return
	}
	// 100,000 more flips: a 12-item array per flip is >= 30 MB
	assert extra < 256 * 1024, '100,000 more loop-carried flips allocated ${extra} B more (${extra / 100_000} B a flip): each flip made a new array'
}

fn test_the_loop_writes_in_its_own_array_only_after_the_first_step() {
	if compiled_off_skip(@FN) {
		return
	}
	// the first value is the caller's: never written (the caller reads it after);
	// the first step may write the thread's spare block (lever 3a), which no one holds
	g_ru_spare_used = 0
	got, reused := clr_run(clr_lib + '[?let [= \$a [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]] [= \$b [\$spin \$a 5]] ($b, \$a)]')
	assert got == "(11, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])", got
	assert g_ru_spare_used <= 1 && reused - g_ru_spare_used == 4, '${reused - g_ru_spare_used} of the 4 steps after the first wrote in place (${g_ru_spare_used} first steps in a spare)'
}

fn test_fannkuch_redux_answers_as_before() {
	prog := clr_lib + '[?def flips (\$p)\n' +
		'  [?loop [= \$p \$p] [= \$f 0]\n' +
		'    [?let [= \$first [\$array:get \$p 1]]\n' +
		'      [?if [= \$first 0] [then [break \$f]] [else [continue [\$rp \$p [+ \$first 1]] [+ \$f 1]]]]]]]\n' +
		'[\$sum [?for [in \$q [\$array:permutations [0, 1, 2, 3, 4, 5, 6]]] [yield [\$flips \$q]]]]'
	got, reused, enters := clr_run_e(prog)
	// the flips of every permutation of 7 items (the game's checksum sums them signed)
	assert got == '${clr_flips_total(7)}', got
	// every flip after a call's first that ran on the compiled tree writes in
	// place (a def native code answers runs none: clr_run_e)
	if enters >= 1000 {
		assert reused > 0, 'none of ${enters} compiled flips wrote in place'
	}
	if enters >= 20_000 {
		assert reused > 1000, 'only ${reused} of ${enters} compiled flips wrote in place'
	}
}

// the escapes: the old array read after the call, kept in another binding, or
// aliased by a let — each answers what the walker answers and writes nothing in place
fn test_a_loop_whose_array_escapes_makes_new_arrays() {
	for prog, want in {
		// the step's other value reads the old array (it is kept in the history)
		'[?def hist (\$p) [?loop [= \$p \$p] [= \$h []] [= \$i 0] [?if [= \$i 3] [then [break \$h]] [else [continue [\$rp \$p 3] [\$array:append \$h \$p] [+ \$i 1]]]]]]\n[\$hist [0, 1, 2, 3]]': '[[0, 1, 2, 3], [2, 1, 0, 3], [0, 1, 2, 3]]'
		// a let aliases it
		'[?def alias (\$p) [?loop [= \$p \$p] [= \$h []] [= \$i 0] [?let [= \$q \$p] [?if [= \$i 3] [then [break \$h]] [else [continue [\$rp \$p 4] [\$array:append \$h \$q] [+ \$i 1]]]]]]]\n[\$alias [0, 1, 2, 3]]': '[[0, 1, 2, 3], [3, 2, 1, 0], [0, 1, 2, 3]]'
		// the loop's answer is the array: each run of the loop starts from the caller's
		'[?def spin2 (\$p) [?loop [= \$p \$p] [= \$i 0] [?if [= \$i 3] [then [break \$p]] [else [continue [\$rp \$p 2] [+ \$i 1]]]]]]\n[?let [= \$x [\$spin2 [0, 1, 2]]] [= \$y [\$spin2 \$x]] (\$x, \$y)]': '([1, 0, 2], [0, 1, 2])'
	} {
		got, reused := clr_run(clr_lib + prog)
		assert got == want, '${prog}: ${got}'
		if !prog.contains('spin2') {
			assert reused == 0, '${prog}: ${reused} steps wrote in place'
		}
	}
}

// clr_flips_total: the flips of every permutation of 0..n-1, counted in V
fn clr_flips_total(n int) int {
	mut p := []int{len: n, init: index}
	mut total := 0
	mut c := []int{len: n}
	total += clr_flips(p)
	mut i := 0
	for i < n {
		if c[i] < i {
			if i % 2 == 0 {
				p[0], p[i] = p[i], p[0]
			} else {
				p[c[i]], p[i] = p[i], p[c[i]]
			}
			total += clr_flips(p)
			c[i]++
			i = 0
		} else {
			c[i] = 0
			i++
		}
	}
	return total
}

fn clr_flips(p0 []int) int {
	mut p := p0.clone()
	mut f := 0
	for p[0] != 0 {
		k := p[0]
		mut a := 0
		mut b := k
		for a < b {
			p[a], p[b] = p[b], p[a]
			a++
			b--
		}
		f++
	}
	return f
}

// https://github.com/cx-home/cx-core-code/issues/297 (perf-297 lever 3a): the
// block a [?loop]'s last flip wrote is dead when the loop is its def's whole body
// and breaks with a number — the next run of a loop on this thread writes its
// first flip there (ru_spare_take), so a call of the def makes no array after the
// thread's first. fannkuch-redux made one array per flips call (two a pair of
// permutations), ~1 of the ~3 blocks a permutation after lever 1.
fn clr_calls_alloc(n int) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := clr_u(clr_lib + '[?def calls (\$a \$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$spin \$a 3]]]]]]]\n' +
		'[\$calls [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] ${n}]')
	g_jsl_enters = 0
	g_jsl_probe = true
	g_native_try_off = true
	// the compiled tree's own reuse is what this reads (g_jsl_enters counts its
	// joins): the compact tier, which answers such a loop whole in one kernel
	// run (compiled_kernel_test's flips cases), is off for it
	g_kernel_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_kernel_off = false
	g_native_try_off = false
	g_jsl_probe = false
	return got.trim_space(), a, g_jsl_enters
}

fn test_a_def_whose_loop_breaks_with_a_number_reuses_its_block_at_the_next_call() {
	if compiled_off_skip(@FN) {
		return
	}
	clr_calls_alloc(10)
	small, a_small, _ := clr_calls_alloc(1000)
	big, a_big, e_big := clr_calls_alloc(101_000)
	// three whole reversals of 12 leave 11 first: 11 a call
	assert small == '11000', small
	assert big == '1111000', big
	assert e_big >= 300_000, 'only ${e_big} of 303,000 flips ran on the compiled tree'
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	assert extra < 256 * 1024, '100,000 more calls allocated ${extra} B more (${extra / 100_000} B a call): each call\'s first flip made a new array'
}

// the spare is never a value anyone holds: the caller's array, a loop's answer
// that is its array, and the answers of [par] workers stay what the walker answers
fn test_a_reused_block_is_never_a_held_value() {
	for prog, want in {
		'[?let [= \$a [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11]] [= \$b [\$spin \$a 5]] [= \$c [\$spin \$a 4]] (\$b, \$c, \$a)]': '(11, 0, [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])'
		'[?def spin2 (\$p) [?loop [= \$p \$p] [= \$i 0] [?if [= \$i 3] [then [break \$p]] [else [continue [\$rp \$p 2] [+ \$i 1]]]]]]\n[?let [= \$x [\$spin2 [0, 1, 2]]] [= \$y [\$spin [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] 3]] [= \$z [\$spin2 [5, 6, 7]]] [= \$w [\$spin [11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0] 2]] (\$x, \$y, \$z, \$w)]': '([1, 0, 2], 11, [6, 5, 7], 11)'
		'[\$sum [?map [\$range 1 64] [using [?fn (\$i) [\$spin [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11] [% \$i 4]]]] [par 4]]]': '352'
	} {
		g_native_try_off = true
		got, _ := clr_run(clr_lib + prog)
		g_native_try_off = false
		assert got == want, '${prog}: ${got}'
	}
}
