module code

import time

// compiled_for_spare_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28], cx interpreted vs Python 3.12 Pool(28)).
// After levers 4b/4c/6 the program allocated 177 B a permutation (perf-297h,
// 11-27, interpreted CX_NATIVE=0, one thread): its rotations and flips none;
// what was left is tally's [?for … [yield [$tally …]]] handed to combine — each
// comprehension a fresh run's buffer table, its buffer grown by doubling, the
// shaped copy and its view element (~560 B a comprehension, 0.21 of them a
// permutation), and a [$sum]/[$max] of a comprehension nested in another
// def's fold took a fresh yield buffer at every level (~120 B). Lever 7: a
// compiled run's comprehension buffer table and fold_for's yield buffers come
// from a per-thread stack and go back to it when the run (the fold) ends,
// their items dropped — a recursion of depth d holds d of them, made once.

fn cfs_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('[?def comb ', '[?def comb${u} ').replace('[\$comb ', '[\$comb${u} ').replace('[?def tl ',
		'[?def tl${u} ').replace('[\$tl ', '[\$tl${u} ').replace('[?def ts ', '[?def ts${u} ').replace('[\$ts ',
		'[\$ts${u} ').replace('[?def cnt ', '[?def cnt${u} ').replace('[\$cnt ', '[\$cnt${u} ').replace('[?def calls ',
		'[?def calls${u} ').replace('[\$calls ', '[\$calls${u} ')
}

// the game's tally shape over plain numbers: no array is made but the comprehension's
const cfs_lib = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def comb (\$ts) {s: [\$sum [?for [in \$t \$ts] [yield \$t.s]]], m: [\$max [?for [in \$t \$ts] [yield \$t.m]]]}]\n' +
	'[?def tl (\$p \$k)\n' +
	'  [?if [= \$k 2]\n' +
	'    [then {s: [- [\$array:get \$p 1] [\$array:get \$p 2]], m: [\$max ([\$array:get \$p 1], [\$array:get \$p 2])]}]\n' +
	'    [else [\$comb [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tl \$p [- \$k 1]]]]]]]]\n' +
	'[?def ts (\$p \$k)\n' +
	'  [?if [= \$k 2]\n' +
	'    [then [\$array:get \$p 1]]\n' +
	'    [else [\$sum [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$ts \$p [- \$k 1]]]]]]]]\n'

fn cfs_alloc(call string) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := cfs_u(cfs_lib + call)
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

fn cfs_eval(prog string) string {
	caps_set_all()
	effects_trace_disable()
	g_native_try_off = true
	got := eval_code('', cfs_u(cfs_lib + prog), 'cx') or { 'ERR ${err.msg()}' }
	g_native_try_off = false
	return got.trim_space()
}

// k=7: 2,520 leaves, 1,100 comprehensions; k=8: 20,160 leaves, 8,801
fn test_a_comprehension_handed_to_a_fold_def_costs_no_buffer() {
	if compiled_off_skip(@FN) {
		return
	}
	cfs_alloc('[\$tl [7, 3, 1, 0, 2, 4, 5, 6] 4]')
	small, a_small := cfs_alloc('[?let [= \$r [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 7]] (\$r.s, \$r.m)]')
	big, a_big := cfs_alloc('[?let [= \$r [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 8]] (\$r.s, \$r.m)]')
	assert small == '(10080, 7)', small
	assert big == '(80640, 7)', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	per := extra / 7701
	// left: each leaf's {s, m} (64 B, ~2.3 a comprehension) and the call's own —
	// ~300 B a comprehension; 735 on 224aa8c7
	assert per < 400, '7,701 more comprehensions allocated ${extra} B more (${per} B a comprehension): the run made a buffer table / grew its buffer'
}

fn test_a_fold_nested_in_a_fold_takes_no_fresh_buffer() {
	if compiled_off_skip(@FN) {
		return
	}
	cfs_alloc('[\$ts [7, 3, 1, 0, 2, 4, 5, 6] 4]')
	small, a_small := cfs_alloc('[\$ts [7, 3, 1, 0, 2, 4, 5, 6] 7]')
	big, a_big := cfs_alloc('[\$ts [7, 3, 1, 0, 2, 4, 5, 6] 8]')
	assert small == '17640', small
	assert big == '141120', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	// 224aa8c7: 119 B a fold (the nested fold's fresh yield buffer); 65 with it kept
	assert extra < 7701 * 96, '7,701 more nested folds allocated ${extra} B more (${extra / 7701} B a fold): a nested fold took a fresh yield buffer'
}

// lever 8: a comprehension's answer passed straight to a pure def that answers a
// number is dead when the call returns — the next answer is laid out in its block
fn test_a_comprehension_answer_dead_in_a_pure_call_is_reused() {
	if compiled_off_skip(@FN) {
		return
	}
	lib := '[?def cnt (\$ts) [\$count \$ts]]\n' +
		'[?def calls (\$n) [?loop [= \$i 0] [= \$s 0] [?if [= \$i \$n] [then [break \$s]] [else [continue [+ \$i 1] [+ \$s [\$cnt [?for [in \$d [\$range 0 5]] [yield [+ \$d \$i]]]]]]]]]]\n'
	cfs_alloc(lib + '[\$calls 10]')
	small, a_small := cfs_alloc(lib + '[\$calls 1000]')
	big, a_big := cfs_alloc(lib + '[\$calls 101000]')
	assert small == '6000', small
	assert big == '606000', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	// 07b04ab2: 336 B a call; the answer's element and items (~240 B) are the
	// difference — what is left is the call's own (88 B)
	assert extra < 100_000 * 128, '100,000 more calls allocated ${extra} B more (${extra / 100_000} B a call): the answer made a new element and items'
}

// a comprehension's answer anyone holds is never a buffer that goes round
fn test_a_held_comprehension_answer_stays() {
	for prog, want in {
		// the answer bound and read after more comprehensions ran
		'[?let [= \$a [?for [in \$d [\$range 0 3]] [yield \$d]]] [= \$b [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 6]] [= \$c [?for [in \$d [\$range 10 12]] [yield \$d]]] (\$a, \$b.s, \$c)]': '((0, 1, 2, 3), 1440, (10, 11, 12))'
		// a def that answers its comprehension argument keeps it
		'[?def keep (\$x) \$x] [?let [= \$a [\$keep [?for [in \$d [\$range 0 2]] [yield [* \$d 2]]]]] [= \$b [\$keep [?for [in \$d [\$range 5 6]] [yield \$d]]]] (\$a, \$b)]': '((0, 2, 4), (5, 6))'
		// a pure def answering a number over an answer bound first: the bound one stays
		'[?def cnt (\$ts) [\$count \$ts]] [?let [= \$a [?for [in \$d [\$range 0 2]] [yield \$d]]] [= \$n [\$cnt \$a]] [= \$m [\$cnt [?for [in \$d [\$range 7 9]] [yield \$d]]]] [= \$b [?for [in \$d [\$range 4 6]] [yield \$d]]] (\$a, \$n, \$m, \$b)]': '((0, 1, 2), 3, 3, (4, 5, 6))'
		// a record answer that holds the comprehension keeps it
		'[?def wrap (\$ts) {n: [\$count \$ts], ts: \$ts}] [?let [= \$w [\$wrap [?for [in \$d [\$range 0 2]] [yield \$d]]]] [= \$x [\$wrap [?for [in \$d [\$range 5 7]] [yield \$d]]]] (\$w.ts, \$x.ts)]': '((0, 1, 2), (5, 6, 7))'
		// nested comprehensions answer every row
		'[?let [= \$r [?for [in \$i [\$range 1 3]] [yield [\$sum [?for [in \$j [\$range 1 \$i]] [yield [\$ts [7, 3, 1, 0, 2, 4, 5, 6] 3]]]]]]] (\$r, 0)]': '((21, 42, 63), 0)'
	} {
		got := cfs_eval(prog)
		assert got == want, '${prog}: ${got}'
	}
}
