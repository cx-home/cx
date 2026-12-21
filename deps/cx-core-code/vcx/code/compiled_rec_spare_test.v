module code

import time

// compiled_rec_spare_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux 12 under [par 28], cx interpreted vs Python 3.12 Pool(28):
// peak RSS). interp-tier-i's probe, 11-27, interpreted CX_NATIVE=0: the same
// 636 MB a run (N=10) reads 12.3 MB resident on one thread and 154.9 MB under
// [par 28] — the collector's headroom at 28 mutators follows the allocation
// rate, so the row is met by the bytes a permutation, not by the pacer. After
// levers 7 + 8 what tally still allocates is its records: each leaf's
// {checksum, most} (64 B) and combine's (64 B a comprehension). The record
// slice: when lever 8 gives a comprehension's answer back (it was the owned
// argument of a pure def that answered a number or a record of numbers), the
// items that were each the fresh record of its own yield die with it — their
// blocks go on a per-thread stack and the next record builds take them.

fn crs_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	mut p := prog
	for name in ['comb', 'tl', 'pick', 'k0', 'mk', 'rotate', 'flips', 'reversed-prefix', 'combine', 'tally'] {
		p = p.replace('[?def ${name} ', '[?def ${name}${u} ').replace('[\$${name} ', '[\$${name}${u} ').replace('[\$${name}]',
			'[\$${name}${u}]')
	}
	return p
}

// the game's tally shape over plain numbers, and three defs for the held cases
const crs_lib = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def comb (\$ts) {s: [\$sum [?for [in \$t \$ts] [yield \$t.s]]], m: [\$max [?for [in \$t \$ts] [yield \$t.m]]]}]\n' +
	'[?def tl (\$p \$k)\n' + '  [?if [= \$k 2]\n' +
	'    [then {s: [- [\$array:get \$p 1] [\$array:get \$p 2]], m: [\$max ([\$array:get \$p 1], [\$array:get \$p 2])]}]\n' +
	'    [else [\$comb [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tl \$p [- \$k 1]]]]]]]]\n' +
	'[?def pick (\$ts) [\$nth \$ts 2]]\n' + '[?def k0 () {s: 1, m: 2}]\n' +
	'[?def mk (\$d) {s: \$d, m: [* \$d 2]}]\n'

fn crs_alloc(call string) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	prog := crs_u(crs_lib + call)
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

// k=7: 2,520 leaves and 1,100 comprehensions (3,620 records); k=8: 20,160
// leaves and 8,801 comprehensions (28,961 records) — 25,341 more records
fn test_a_tally_of_records_makes_no_record_a_comprehension() {
	if compiled_off_skip(@FN) {
		return
	}
	crs_alloc('[\$tl [7, 3, 1, 0, 2, 4, 5, 6] 4]')
	small, a_small := crs_alloc('[?let [= \$r [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 7]] (\$r.s, \$r.m)]')
	big, a_big := crs_alloc('[?let [= \$r [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 8]] (\$r.s, \$r.m)]')
	assert small == '(10080, 7)', small
	assert big == '(80640, 7)', big
	extra := if a_big > a_small { a_big - a_small } else { u64(0) }
	per := extra / 25341
	// a record is 64 B; with levers 7 + 8 alone every one of them is made
	assert per < 8, '25,341 more records allocated ${extra} B more (${per} B a record): a dead comprehension answer\'s records were not taken again'
}

// an answer bound to a name is nobody's owned argument: its records stay
fn test_a_bound_answers_records_stay() {
	got, _ := crs_alloc('[?let [= \$xs [?for [in \$d [\$range 0 3]] [yield [\$mk \$d]]]] [= \$c [\$comb \$xs]] [= \$z [\$mk 9]] [= \$y [\$mk 8]] (\$c.s, \$c.m, [\$nth \$xs 2].s, [\$nth \$xs 4].m)]')
	assert got == '(6, 6, 1, 6)', got
}

// the pure def answers one of the items: that record is the answer, not a spare
fn test_an_item_that_is_the_calls_answer_stays() {
	got, _ := crs_alloc('[?let [= \$a [\$pick [?for [in \$d [\$range 0 3]] [yield [\$mk \$d]]]]] [= \$b [\$comb [?for [in \$d [\$range 5 8]] [yield [\$mk \$d]]]]] [= \$z [\$mk 9]] [= \$y [\$mk 8]] (\$a.s, \$a.m, \$b.s, \$b.m, \$z.s, \$y.s)]')
	assert got == '(1, 2, 26, 16, 9, 8)', got
}

// a yield that reads a record someone else holds made no fresh record
fn test_a_yielded_record_held_elsewhere_stays() {
	got, _ := crs_alloc('[?let [= \$r [\$mk 5]] [= \$c [\$comb [?for [in \$d [\$range 0 3]] [yield \$r]]]] [= \$z [\$mk 9]] [= \$y [\$mk 8]] (\$r.s, \$r.m, \$c.s, \$z.s, \$y.m)]')
	assert got == '(5, 10, 20, 9, 16)', got
	got2, _ := crs_alloc('[?let [= \$h [\$mk 4]] [= \$c [\$comb [?for [in \$d [\$range 0 2]] [yield [?if [= \$d 1] [then \$h] [else [\$mk \$d]]]]]]] [= \$z [\$mk 7]] [= \$y [\$mk 8]] (\$h.s, \$h.m, \$c.s, \$z.s, \$y.s)]')
	assert got2 == '(4, 8, 6, 7, 8)', got2
}

// a def of no parameter answering a literal record: every call's record is its
// own (were its answer kept between calls, a reused block would change it)
fn test_a_constant_defs_record_is_not_taken() {
	got, _ := crs_alloc('[?let [= \$k [\$k0]] [= \$c [\$comb [?for [in \$d [\$range 0 3]] [yield [\$k0]]]]] [= \$z [\$mk 9]] [= \$y [\$mk 8]] [= \$k2 [\$k0]] (\$k.s, \$k.m, \$c.s, \$c.m, \$k2.s, \$k2.m, \$z.s, \$y.s)]')
	assert got == '(1, 2, 4, 2, 1, 2, 9, 8)', got
}

// the same program many times in one run: every answer equal (a record given
// back while something still read it would change a later answer)
fn test_repeated_tallies_answer_the_same() {
	first, _ := crs_alloc('[?let [= \$r [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 6]] (\$r.s, \$r.m)]')
	for _ in 0 .. 20 {
		again, _ := crs_alloc('[?let [= \$r [\$tl [7, 3, 1, 0, 2, 4, 5, 6] 6]] (\$r.s, \$r.m)]')
		assert again == first, again
	}
	assert first == '(1440, 7)', first
}

// the game's own defs (fannkuch-redux.cx, verbatim): a rotation a level, each
// alive until its subtree is tallied
const crs_game = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def rotate (\$p \$len \$d)\n' +
	'  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]],\n' +
	'                [\$array:subarray \$p 1 \$d],\n' +
	'                [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def flips (\$p)\n' + '  [?loop [= \$p \$p] [= \$flips 0]\n' +
	'    [?let [= \$first [\$array:get \$p 1]]\n' + '      [?if [= \$first 0]\n' +
	'        [then [break \$flips]]\n' +
	'        [else [continue [\$reversed-prefix \$p [+ \$first 1]] [+ \$flips 1]]]]]]]\n' +
	'[?def reversed-prefix (\$p \$len)\n' +
	'  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def combine (\$tallies)\n' +
	'  {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]],\n' +
	'   most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]\n' +
	'[?def tally (\$p \$k)\n' + '  [?if [= \$k 2]\n' +
	'    [then [?let [= \$even [\$flips \$p]] [= \$odd [\$flips [\$rotate \$p 2 1]]]\n' +
	'            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]\n' +
	'    [else [\$combine [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tally [\$rotate \$p \$k \$d] [- \$k 1]]]]]]]]\n'

fn crs_game_alloc(calls int) (string, u64) {
	caps_set_all()
	effects_trace_disable()
	mut lets := ''
	for i in 0 .. calls {
		lets += ' [= \$r${i} [\$tally \$p 7]]'
	}
	prog := crs_u(crs_game +
		'[?let [= \$p [?for-array [in \$i [\$range 0 9]] [yield \$i]]]${lets} [= \$r [\$tally \$p 7]] (\$r.checksum, \$r.most)]')
	g_native_try_off = true
	a0 := gc_thread_allocated()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_native_try_off = false
	return got.trim_space(), a
}

// tally at 7 of a 10-item array: 5,040 permutations, five rotations alive above
// the leaf, 21 records alive at once. One program calls it twice, one five
// times (what a program pays once — its defs' compiled forms — is in both).
// Before: two spare entries a thread served the rotations of two levels (one in
// 24 permutations made a new block, ~270 B); every comprehension over a range
// paid its bounds' array and an error value for the name check (56 B); the
// answer of five items lost its block to the next answer of three (288 B);
// with levers 7 + 8 alone every record was made (64 B a leaf and a level)
fn test_the_games_tally_allocates_nothing_a_permutation() {
	if compiled_off_skip(@FN) {
		return
	}
	crs_game_alloc(1)
	two, a2 := crs_game_alloc(1)
	five, a5 := crs_game_alloc(4)
	assert two == '(228, 16)', two
	assert five == '(228, 16)', five
	extra := if a5 > a2 { a5 - a2 } else { u64(0) }
	per := extra / 15120
	assert per < 2, '15,120 more permutations allocated ${extra} B more (${per} B a permutation)'
}
