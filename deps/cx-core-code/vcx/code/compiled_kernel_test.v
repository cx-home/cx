module code

import os
import time

// compiled_kernel_test.v — https://github.com/cx-home/cx-core-code/issues/308
// (the interpreted rows: n-body 6.25x CPython's instructions a step). n-body's
// `pull` — two gets, seven lets, twenty float operations, two records, two puts
// — ran 23,367 instructions and allocated 864 B in five blocks a call on the
// compiled tree (two records, an array per put, and the sqrt forward's
// argument). The compact tier (compiled_kernel.v) lowers such a straight-line
// body once to flat operations over registers: the call allocates its two
// records and ONE array, and answers the bits the tree answers.
//
// The cost test is an allocation count (bytes a call), not a time: it reads the
// same on a loaded box. Red on core main dc85fb54 (no kernel): 629 B a call of
// pull over three bodies against the 520 bound (two records, two arrays and the
// sqrt call's argument array), 2,517 B a fold of four pulls against 900, and no
// kernel run to count.

fn ck_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	mut p := prog
	for name in ['squared', 'pull', 'body', 'mkp', 'spin', 'bodies3', 'unread', 'halve', 'far',
		'norm', 'fold3', 'pairs3', 'keep', 'foldkeep', 'adv', 'many', 'manyadv', 'advance', 'steps',
		'tug', 'advtag', 'stepstag', 'advkeep', 'stepskeep', 'advsrc', 'stepsprev', 'stepstwice',
		'cumul', 'drawlines', 'drawstep', 'drawout', 'fkflips', 'fkrev', 'fkrun', 'fkperm', 'fkheld',
		'upto', 'fkrot', 'fkcomb', 'fktally', 'fkall', 'fkleaves'] {
		p = p.replace('[?def ${name} ', '[?def ${name}${u} ').replace('[\$${name} ', '[\$${name}${u} ').replace('[\$${name}]',
			'[\$${name}${u}]')
	}
	return p
}

const ck_lib = "[?lib 'cx-stdlib/array' as=array]\n[?lib 'cx-stdlib/math' as=math]\n" +
	'[?const dt 0.01e0]\n' +
	'[?def squared (\$dx \$dy \$dz) [+ [* \$dx \$dx] [* \$dy \$dy] [* \$dz \$dz]]]\n' +
	'[?def pull (\$bodies \$p)\n' +
	'  [?let [= \$a [\$array:get \$bodies \$p.i]] [= \$b [\$array:get \$bodies \$p.j]]\n' +
	'        [= \$dx [- \$a.x \$b.x]] [= \$dy [- \$a.y \$b.y]] [= \$dz [- \$a.z \$b.z]]\n' +
	'        [= \$d2 [\$squared \$dx \$dy \$dz]]\n' +
	'        [= \$mag [/ \$dt [* \$d2 [\$math:sqrt \$d2]]]]\n' +
	'    [\$array:put [\$array:put \$bodies \$p.i\n' +
	'                   {x: \$a.x, y: \$a.y, z: \$a.z,\n' +
	'                    vx: [- \$a.vx [* [* \$dx \$b.mass] \$mag]], vy: [- \$a.vy [* [* \$dy \$b.mass] \$mag]], vz: [- \$a.vz [* [* \$dz \$b.mass] \$mag]],\n' +
	'                    mass: \$a.mass}]\n' +
	'                \$p.j\n' +
	'                {x: \$b.x, y: \$b.y, z: \$b.z,\n' +
	'                 vx: [+ \$b.vx [* [* \$dx \$a.mass] \$mag]], vy: [+ \$b.vy [* [* \$dy \$a.mass] \$mag]], vz: [+ \$b.vz [* [* \$dz \$a.mass] \$mag]],\n' +
	'                 mass: \$b.mass}]]]\n' +
	'[?def body (\$x \$y \$z \$vx \$vy \$vz \$mass) {x: \$x, y: \$y, z: \$z, vx: \$vx, vy: \$vy, vz: \$vz, mass: \$mass}]\n' +
	'[?def mkp (\$i \$j) {i: \$i, j: \$j}]\n' +
	'[?def bodies3 () [[\$body 0.0e0 0.0e0 0.0e0 0.0e0 0.0e0 0.0e0 39.47841760435743e0],\n' +
	'  [\$body 4.84143144246472090e+00 -1.16032004402742839e+00 -1.03622044471123109e-01 0.606326392995832e0 2.81198684491626e0 -0.02521836165988763e0 0.03769367487038949e0],\n' +
	'  [\$body 8.34336671824457987e+00 4.12479856412430479e+00 -4.03523417114321381e-01 -1.0107743461787924e0 1.8256623712304119e0 0.008415761376584154e0 0.011286326131968767e0]]]\n' +
	'[?def spin (\$A \$p \$n)\n' +
	'  [?loop [= \$k 0] [= \$acc \$A]\n' +
	'    [?if [= \$k \$n] [then [break \$acc]] [else [continue [+ \$k 1] [\$pull \$acc \$p]]]]]]\n'

// the fold of n-body's advance (its ten pairs are three here), its step a call of pull;
// `many` folds n times over its own answer, as the game's loop does
const ck_fold = ck_lib + '[?def pairs3 () ([\$mkp 1 2], [\$mkp 1 3], [\$mkp 2 3], [\$mkp 1 3])]\n' +
	'[?def fold3 (\$bodies \$pairs) [?reduce \$pairs [using [?fn (\$bs \$p) [\$pull \$bs \$p]]] [init \$bodies]]]\n' +
	'[?def many (\$A \$pairs \$n)\n' +
	'  [?loop [= \$k 0] [= \$acc \$A]\n' +
	'    [?if [= \$k \$n] [then [break \$acc]] [else [continue [+ \$k 1] [\$fold3 \$acc \$pairs]]]]]]\n'

struct CkRun {
	got     string
	bytes   u64
	runs    u64
	bails   u64
	builds  u64
	inplace u64
	forin   u64
	spare   u64
	scans   u64
}

// ck_run evaluates prog with native code answering no call (the issue's cell is
// CX_NATIVE=0) and the kernel on or off
fn ck_run(prog string, kernel bool) CkRun {
	caps_set_all()
	effects_trace_disable()
	p := ck_u(prog)
	g_native_try_off = true
	g_kernel_off = !kernel
	g_kernel_probe = true
	g_kernel_runs = 0
	g_kernel_bails = 0
	g_kernel_builds = 0
	g_kernel_inplace = 0
	g_kernel_forin = 0
	g_kernel_spare = 0
	g_kernel_scans = 0
	a0 := gc_thread_allocated()
	got := eval_code('', p, 'cx') or { 'ERR ${err.msg()}' }
	a := gc_thread_allocated() - a0
	g_kernel_probe = false
	g_kernel_off = false
	g_native_try_off = false
	return CkRun{
		got:    got.trim_space()
		bytes:  a
		runs:   g_kernel_runs
		bails:  g_kernel_bails
		builds: g_kernel_builds
		inplace: g_kernel_inplace
		forin:  g_kernel_forin
		spare:  g_kernel_spare
		scans:  g_kernel_scans
	}
}

fn ck_spin(n int) string {
	return ck_lib + '[\$spin [\$bodies3] [\$mkp 1 3] ${n}]'
}

// both: the program's answer with the kernel and without it — the same text
fn ck_both(prog string) (CkRun, CkRun) {
	on := ck_run(prog, true)
	off := ck_run(prog, false)
	assert on.got == off.got, 'the kernel answered\n${on.got}\nthe tree\n${off.got}'
	assert off.runs == 0 && off.builds == 0, 'CX_KERNEL=0 ran ${off.runs} kernels (${off.builds} built)'
	return on, off
}

fn test_pull_allocates_two_records_and_one_array_a_call() {
	if compiled_off_skip(@FN) {
		return
	}
	ck_run(ck_spin(10), true)
	small := ck_run(ck_spin(1000), true)
	big := ck_run(ck_spin(101_000), true)
	assert !big.got.starts_with('ERR'), big.got
	extra := if big.bytes > small.bytes { big.bytes - small.bytes } else { u64(0) }
	per := extra / 100_000
	// two 7-field records and one 3-item array (480 B); the tree made a second
	// array for the first put and the sqrt call's argument array (629 B)
	assert per <= 520, 'a call of pull allocated ${per} B (bound 520: two records and ONE array)'
}

fn test_every_call_of_pull_after_the_first_runs_its_kernel() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ck_run(ck_spin(5000), true)
	assert r.builds >= 1, 'no kernel was built for pull'
	assert r.bails == 0, '${r.bails} kernel runs left by a guard'
	// the first calls run on the tree (they fill the field sites' shape positions)
	// (squared and math:sqrt are inlined: a kernel run is a call of pull)
	assert r.runs >= 4990 && r.runs <= 5000, '${r.runs} of 5,000 calls of pull ran its kernel'
}

fn test_the_kernel_answers_the_trees_bits() {
	if compiled_off_skip(@FN) {
		return
	}
	// 37 pulls of bodies 1 and 3, then of 2 and 3 and of 1 and 2: every float of
	// every body, printed in full
	for pair in ['[\$mkp 1 3]', '[\$mkp 2 3]', '[\$mkp 1 2]'] {
		on, _ := ck_both(ck_lib + '[\$spin [\$bodies3] ${pair} 37]')
		assert on.runs > 30, '${on.runs} kernel runs of 37 calls'
		assert on.got.contains('vx'), on.got
	}
	// squared alone (a def whose body is one fused sum) and under a sqrt
	on, _ := ck_both(ck_lib +
		'[?def norm (\$a \$b \$c) [\$math:sqrt [\$squared \$a \$b \$c]]]\n' +
		'[?loop [= \$k 0] [= \$acc 0.3e0] [?if [= \$k 200] [then [break \$acc]] [else [continue [+ \$k 1] [\$norm 0.1e0 \$acc 0.7e0]]]]]')
	assert on.runs > 190, '${on.runs} kernel runs of 200 calls of norm'
}

fn test_a_guard_leaves_the_call_to_the_tree() {
	// a position past the array: the tree's refusal, word for word
	on, _ := ck_both(ck_lib + '[\$spin [\$bodies3] [\$mkp 1 4] 20]')
	assert on.got.contains('out of range') || on.got.starts_with('ERR'), on.got
	// an int field among the floats (mass: 2): the tree's own lanes answer it
	ck_both(ck_lib +
		'[\$spin [[\$body 0.0e0 0.0e0 0.0e0 0.0e0 0.0e0 0.0e0 2], [\$body 1.0e0 2.0e0 3.0e0 0.1e0 0.2e0 0.3e0 3], [\$body 4.0e0 5.0e0 6.0e0 0.1e0 0.2e0 0.3e0 1.5e0]] [\$mkp 1 2] 20]')
	// two bodies at one place: the distance is zero, the divisor too
	ck_both(ck_lib +
		'[\$spin [[\$body 1.0e0 2.0e0 3.0e0 0.0e0 0.0e0 0.0e0 2.0e0], [\$body 1.0e0 2.0e0 3.0e0 0.1e0 0.2e0 0.3e0 3.0e0]] [\$mkp 1 2] 20]')
	// a record of another shape in the array (a key more)
	ck_both(ck_lib +
		'[\$spin [{x: 0.0e0, y: 0.0e0, z: 0.0e0, vx: 0.0e0, vy: 0.0e0, vz: 0.0e0, mass: 2.0e0, name: "sun"}, [\$body 1.0e0 2.0e0 3.0e0 0.1e0 0.2e0 0.3e0 3.0e0]] [\$mkp 1 2] 20]')
	// an array of 40 bodies: a put makes a persistent vector (arr_native_put)
	ck_both(ck_lib +
		'[\$spin [?for-array [in \$i [\$range 1 40]] [yield [\$body [* 1.5e0 \$i] 2.0e0 3.0e0 0.1e0 0.2e0 0.3e0 3.0e0]]] [\$mkp 2 39] 20]')
}

fn test_a_binding_the_body_never_reads_is_still_evaluated() {
	// the tree evaluates a binding whether or not the body reads it; the kernel
	// lowers a binding where it is read — so a def with an unread one stays on
	// the tree (its get in range here: only the run count tells)
	on, _ := ck_both(ck_lib +
		'[?def unread (\$A \$x) [?let [= \$gone [\$array:get \$A 1]] [= \$y [* \$x 2.0e0]] [+ \$y 1.0e0]]]\n' +
		'[?loop [= \$k 0] [= \$acc 0.5e0] [?if [= \$k 20] [then [break \$acc]] [else [continue [+ \$k 1] [\$unread [1, 2] 0.25e0]]]]]')
	assert on.runs == 0, 'a def with an unread binding ran its kernel ${on.runs} times'
	// out of range: the tree's refusal either way
	ck_both(ck_lib +
		'[?def unread (\$A \$x) [?let [= \$gone [\$array:get \$A 9]] [= \$y [* \$x 2.0e0]] [+ \$y 1.0e0]]]\n' +
		'[?loop [= \$k 0] [= \$acc 0.5e0] [?if [= \$k 20] [then [break \$acc]] [else [continue [+ \$k 1] [\$unread [1, 2] 0.25e0]]]]]')
	// an inlined call's argument the callee never reads, in range and out of it
	for pos in [1, 9] {
		ck_both(ck_lib + '[?def halve (\$x \$unused) [* \$x 0.5e0]]\n' +
			'[?def far (\$A \$x) [\$halve \$x [\$array:get \$A ${pos}]]]\n' +
			'[?loop [= \$k 0] [= \$acc 0.5e0] [?if [= \$k 20] [then [break \$acc]] [else [continue [+ \$k 1] [\$far [1, 2] 0.25e0]]]]]')
	}
}

// ── a fold's accumulator written in place ──

fn ck_many(n int) string {
	return ck_fold + '[\$many [\$bodies3] [\$pairs3] ${n}]'
}

fn test_a_fold_of_pulls_makes_one_array_and_a_record_a_body() {
	if compiled_off_skip(@FN) {
		return
	}
	ck_run(ck_many(10), true)
	small := ck_run(ck_many(1000), true)
	big := ck_run(ck_many(21_000), true)
	assert !big.got.starts_with('ERR'), big.got
	extra := if big.bytes > small.bytes { big.bytes - small.bytes } else { u64(0) }
	per := extra / 20_000
	// a fold of four pulls over three bodies: the first pull copies the array and
	// builds two records, the second builds the third body's; the rest write in
	// place. On the tree: four pulls of 864 B
	assert per <= 900, 'a fold of four pulls allocated ${per} B (bound 900: one array and three records; the tree made eight records and eight arrays)'
	assert big.inplace >= 2 * 20_000, '${big.inplace} of ${4 * 21_000} steps wrote the fold\'s array in place'
}

fn test_a_fold_written_in_place_answers_the_trees_bits() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_many(57))
	assert on.inplace > 100, '${on.inplace} steps in place'
	// a pair of one body with itself: both puts write one position
	ck_both(ck_fold + '[\$fold3 [\$bodies3] ([\$mkp 1 2], [\$mkp 2 2], [\$mkp 2 2], [\$mkp 3 1])]')
	// a position out of range in the third step: the tree's refusal, the steps before it unseen
	ck_both(ck_fold + '[?let [= \$A [\$bodies3]] [= \$B [\$fold3 \$A ([\$mkp 1 2], [\$mkp 1 3], [\$mkp 2 7])]] (\$A, \$B)]')
}

fn test_a_value_someone_else_holds_is_copied_not_written() {
	// the caller's array and its records are never written: $A reads after the
	// fold as it read before
	on, _ := ck_both(ck_fold +
		'[?let [= \$A [\$bodies3]] [= \$B [\$fold3 \$A [\$pairs3]]] [= \$C [\$fold3 \$B [\$pairs3]]] [= \$D [\$fold3 \$B [\$pairs3]]] (\$A, \$B, \$C, \$D)]')
	before := ck_run(ck_fold + '[\$bodies3]', false)
	assert on.got.contains(before.got.trim('[]')), 'the fold wrote its caller\'s array:\n${on.got}'
	// the same array folded twice from one binding answers one thing twice
	assert on.got.count('vx') == 12, on.got
	// a step whose records keep the record they were made from (prev: $a): the
	// old record is held by the new one, so no position is ever written in place
	keep := ck_fold +
		'[?def keep (\$bodies \$p)\n' +
		'  [?let [= \$a [\$array:get \$bodies \$p.i]] [= \$b [\$array:get \$bodies \$p.j]]\n' +
		'    [\$array:put [\$array:put \$bodies \$p.i {x: [+ \$a.x \$b.x], prev: \$b}] \$p.j {x: [- \$b.x \$a.x], prev: \$a}]]]\n' +
		'[?def foldkeep (\$bodies \$pairs) [?reduce \$pairs [using [?fn (\$bs \$p) [\$keep \$bs \$p]]] [init \$bodies]]]\n' +
		'[\$foldkeep [{x: 1.5e0, prev: 0}, {x: 2.5e0, prev: 0}, {x: 4.0e0, prev: 0}] ([\$mkp 1 2], [\$mkp 1 3], [\$mkp 2 3], [\$mkp 1 2], [\$mkp 1 3])]'
	kon, _ := ck_both(keep)
	assert kon.inplace == 0, 'a step that keeps the records it reads wrote ${kon.inplace} times in place'
	// a step that answers the accumulator inside a record is not a put chain over it
	ck_both(ck_fold +
		'[?def foldkeep (\$bodies \$pairs) [?reduce \$pairs [using [?fn (\$bs \$p) [\$array:put \$bs \$p.i {x: 1.0e0, all: \$bs}]]] [init \$bodies]]]\n' +
		'[\$foldkeep [{x: 1.5e0, all: 0}, {x: 2.5e0, all: 0}] ([\$mkp 1 2], [\$mkp 2 1], [\$mkp 1 2])]')
}

// ── a comprehension's yield ──

fn test_a_yield_of_a_record_runs_its_kernel() {
	if compiled_off_skip(@FN) {
		return
	}
	prog := ck_lib +
		'[?def adv (\$bodies) [?for-array [in \$b \$bodies]\n' +
		'  [yield {x: [+ \$b.x [* \$dt \$b.vx]], y: [+ \$b.y [* \$dt \$b.vy]], z: [+ \$b.z [* \$dt \$b.vz]], vx: \$b.vx, vy: \$b.vy, vz: \$b.vz, mass: \$b.mass}]]]\n' +
		'[?def manyadv (\$A \$n) [?loop [= \$k 0] [= \$acc \$A] [?if [= \$k \$n] [then [break \$acc]] [else [continue [+ \$k 1] [\$adv \$acc]]]]]]\n' +
		'[\$manyadv [\$bodies3] 400]'
	on, _ := ck_both(prog)
	assert on.bails == 0, '${on.bails} kernel runs left by a guard'
	assert on.runs >= 3 * 400 - 12, '${on.runs} of 1,200 yields ran their kernel'
}

// ── the game's step: a comprehension over the fold's own array, in a loop ──
// (slice 3a, https://github.com/cx-home/cx-core-code/issues/308). n-body's
// `advance` is a [?for-array] over the fold of pulls; the game's loop hands each
// answer to the next advance. At 1048868e a turn made the fold's array and a
// record a body (its first step copies), then the comprehension's array and a
// record a body again: 1,480 B a turn over three bodies. The comprehension
// writes its yields in the records the fold built and answers the fold's array;
// the loop's array of the turn before, dead, is where the next fold copies: no
// block a turn.

const ck_yield = '{x: [+ \$b.x [* \$dt \$b.vx]], y: [+ \$b.y [* \$dt \$b.vy]], z: [+ \$b.z [* \$dt \$b.vz]], vx: \$b.vx, vy: \$b.vy, vz: \$b.vz, mass: \$b.mass}'

const ck_step = ck_fold +
	'[?def advance (\$bodies \$pairs)\n' +
	'  [?for-array [in \$b [?reduce \$pairs [using [?fn (\$bs \$p) [\$pull \$bs \$p]]] [init \$bodies]]]\n' +
	'    [yield ${ck_yield}]]]\n' +
	'[?def steps (\$A \$pairs \$n)\n' +
	'  [?loop [= \$k 0] [= \$bodies \$A]\n' +
	'    [?if [= \$k \$n] [then [break \$bodies]] [else [continue [+ \$k 1] [\$advance \$bodies \$pairs]]]]]]\n'

fn ck_steps(n int) string {
	return ck_step + '[\$steps [\$bodies3] [\$pairs3] ${n}]'
}

fn test_a_step_of_the_game_makes_no_block() {
	if compiled_off_skip(@FN) {
		return
	}
	ck_run(ck_steps(10), true)
	small := ck_run(ck_steps(1000), true)
	big := ck_run(ck_steps(21_000), true)
	assert !big.got.starts_with('ERR'), big.got
	extra := if big.bytes > small.bytes { big.bytes - small.bytes } else { u64(0) }
	per := extra / 20_000
	assert per <= 48, 'a turn of advance allocated ${per} B (bound 48: no array and no record; 1048868e made two arrays and six records)'
	assert big.forin >= 20_900, '${big.forin} of 21,000 comprehensions answered their fold\'s array'
	assert big.spare >= 20_900, '${big.spare} of 21,000 folds copied into the loop\'s dead array'
}

fn test_a_step_written_in_place_answers_the_trees_bits() {
	if compiled_off_skip(@FN) {
		return
	}
	for n in [1, 2, 3, 4, 5, 57] {
		on, _ := ck_both(ck_steps(n))
		if n == 57 {
			assert on.forin > 50, '${on.forin} comprehensions in place of 57'
			assert on.spare > 45, '${on.spare} folds over the spare of 57'
		}
	}
	// a position out of range in the fold's third step at every turn: the tree's
	// refusal, nothing of the steps before it seen
	ck_both(ck_step + '[\$steps [\$bodies3] ([\$mkp 1 2], [\$mkp 1 3], [\$mkp 2 7]) 5]')
	// two bodies meeting at one place some turns in is the tree's to answer
	ck_both(ck_step +
		'[\$steps [[\$body 0.0e0 0.0e0 0.0e0 1.0e0 0.0e0 0.0e0 0.0e0], [\$body 0.05e0 0.0e0 0.0e0 0.0e0 0.0e0 0.0e0 0.0e0], [\$body 9.0e0 9.0e0 9.0e0 0.0e0 0.0e0 0.0e0 0.0e0]] [\$pairs3] 9]')
}

fn test_a_step_never_writes_a_value_someone_holds() {
	// the loop's first array is its caller's; every answer is read again after
	// later runs wrote their own arrays and spares
	on, _ := ck_both(ck_step +
		'[?let [= \$A [\$bodies3]] [= \$B [\$steps \$A [\$pairs3] 5]] [= \$C [\$steps \$B [\$pairs3] 7]] [= \$D [\$steps \$B [\$pairs3] 7]] [= \$E [\$steps \$C [\$pairs3] 1]] (\$A, \$B, \$C, \$D, \$E, \$B, \$A)]')
	before := ck_run(ck_fold + '[\$bodies3]', false)
	assert on.got.contains(before.got.trim('[]')), 'a step wrote its caller\'s array:\n${on.got}'
	// the fold bound to a name and read after the comprehension
	ck_both(ck_fold +
		'[?def advsrc (\$bodies \$pairs)\n' +
		'  [?let [= \$f [?reduce \$pairs [using [?fn (\$bs \$p) [\$pull \$bs \$p]]] [init \$bodies]]]\n' +
		'        [= \$g [?for-array [in \$b \$f] [yield ${ck_yield}]]] (\$f, \$g, \$f)]]\n' +
		'[\$advsrc [\$advsrc [\$bodies3] [\$pairs3]] [\$pairs3]]')
	// a yield that keeps its item: the fold's record is held by the answer
	kon, _ := ck_both(ck_fold +
		'[?def advkeep (\$bodies \$pairs)\n' +
		'  [?for-array [in \$b [?reduce \$pairs [using [?fn (\$bs \$p) [\$pull \$bs \$p]]] [init \$bodies]]]\n' +
		'    [yield {x: [+ \$b.x 1.0e0], y: \$b.y, z: \$b.z, vx: \$b.vx, vy: \$b.vy, vz: \$b.vz, mass: \$b}]]]\n' +
		'[?def stepskeep (\$A \$pairs \$n)\n' +
		'  [?loop [= \$k 0] [= \$bodies \$A]\n' +
		'    [?if [= \$k \$n] [then [break \$bodies]] [else [continue [+ \$k 1] [\$advkeep \$bodies \$pairs]]]]]]\n' +
		'[\$stepskeep [\$bodies3] [\$pairs3] 1]')
	assert kon.forin == 0, 'a yield that keeps its item was written over it ${kon.forin} times'
	// a loop that keeps the turn before in a second slot: the old array is read
	// after the next call, so it is never a spare
	pon, _ := ck_both(ck_step +
		'[?def stepsprev (\$A \$pairs \$n)\n' +
		'  [?loop [= \$k 0] [= \$bodies \$A] [= \$prev \$A]\n' +
		'    [?if [= \$k \$n] [then [break (\$prev, \$bodies)]] [else [continue [+ \$k 1] [\$advance \$bodies \$pairs] \$bodies]]]]]\n' +
		'[\$stepsprev [\$bodies3] [\$pairs3] 9]')
	assert pon.spare == 0, 'a loop that keeps its old array gave it away ${pon.spare} times'
	// two advances a turn: the inner answer is the outer's argument alone
	ck_both(ck_step +
		'[?def stepstwice (\$A \$pairs \$n)\n' +
		'  [?loop [= \$k 0] [= \$bodies \$A]\n' +
		'    [?if [= \$k \$n] [then [break \$bodies]] [else [continue [+ \$k 1] [\$advance [\$advance \$bodies \$pairs] \$pairs]]]]]]\n' +
		'[\$stepstwice [\$bodies3] [\$pairs3] 9]')
}

fn test_a_record_holding_a_value_is_never_a_spare() {
	// the records carry a text and a record besides their number: the
	// comprehension still writes the fold's records, but the answer holds what
	// others hold, so the loop's old array is left to the collector
	prog := ck_lib +
		'[?def tug (\$bodies \$p)\n' +
		'  [?let [= \$a [\$array:get \$bodies \$p.i]] [= \$b [\$array:get \$bodies \$p.j]]\n' +
		'    [\$array:put [\$array:put \$bodies \$p.i {x: [+ \$a.x \$b.x], tag: \$a.tag, in: \$a.in}] \$p.j {x: [- \$b.x \$a.x], tag: \$b.tag, in: \$b.in}]]]\n' +
		'[?def advtag (\$bodies \$pairs)\n' +
		'  [?for-array [in \$b [?reduce \$pairs [using [?fn (\$bs \$p) [\$tug \$bs \$p]]] [init \$bodies]]]\n' +
		'    [yield {x: [* \$b.x 0.5e0], tag: \$b.tag, in: \$b.in}]]]\n' +
		'[?def stepstag (\$A \$pairs \$n)\n' +
		'  [?loop [= \$k 0] [= \$bodies \$A]\n' +
		'    [?if [= \$k \$n] [then [break \$bodies]] [else [continue [+ \$k 1] [\$advtag \$bodies \$pairs]]]]]]\n' +
		'[?let [= \$A [{x: 1.5e0, tag: "a", in: {n: 1}}, {x: 2.5e0, tag: "b", in: {n: 2}}, {x: 4.0e0, tag: "c", in: {n: 3}}]]\n' +
		'      [= \$B [\$stepstag \$A ([\$mkp 1 2], [\$mkp 1 3], [\$mkp 2 3]) 12]] (\$A, \$B)]'
	on, _ := ck_both(prog)
	assert on.spare == 0, 'records holding a text and a record were given away ${on.spare} times'
}

// fasta's draws (https://github.com/cx-home/cx-core-code/issues/308, the second
// program of its bar): a line is a [?reduce] over an int range whose step moves
// a linear congruential seed (int * + %), reads it as a float (cast, /), takes
// the first letter of a cumulative table whose probability exceeds it
// ([$first [?for [in ($p, $letter) $rows] [where [> $p $r]] [take 1] [yield
// $letter]]]) and answers {seed, text + letter}. On 4ffe9ddb the step runs on
// the tree at every letter (86,227 instructions a unit of N against CPython's
// 20,086): no kernel is asked for a fold over a range. The outer fold keeps
// the last line and the seed.
const ck_draw = '[?const im 139968]\n' +
	'[?def cumul (\$table)\n' +
	'  [?to-sequence [?zip [?drop 1 [?scan \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]\n' +
	'                      [?for [in \$row \$table] [yield [\$nth \$row 1]]]]]]\n' +
	'[?def drawlines (\$table \$lines \$width \$seed)\n' +
	'  [?let [= \$rows [\$cumul \$table]]\n' +
	'    [?reduce [\$range 1 \$lines] [using [?fn (\$state \$at)\n' +
	'      [?let [= \$line [?reduce [\$range 1 \$width] [using [?fn (\$line \$_)\n' +
	'                       [?let [= \$s [% [+ [* \$line.seed 3877] 29573] \$im]] [= \$r [/ [cast \$s :float] [cast \$im :float]]]\n' +
	'                         {seed: \$s,\n' +
	'                          text: [\$concat \$line.text [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]}]]]\n' +
	'                     [init {seed: \$state.seed, text: \'\'}]]]\n' +
	'        {acc: \$line.text, seed: \$line.seed}]]]\n' +
	'      [init {acc: \'\', seed: \$seed}]]]]\n'

const ck_iub = "(('a', 0.27e0), ('c', 0.12e0), ('g', 0.12e0), ('t', 0.27e0), ('B', 0.02e0), ('D', 0.02e0), ('H', 0.02e0), ('K', 0.02e0), ('M', 0.02e0), ('N', 0.02e0), ('R', 0.02e0), ('S', 0.02e0), ('V', 0.02e0), ('W', 0.02e0), ('Y', 0.02e0))"

fn ck_draws(table string, lines int, width int, seed string) string {
	return ck_draw + '[\$drawlines ${table} ${lines} ${width} ${seed}]'
}

fn test_a_draw_of_fasta_runs_its_kernel() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_draws(ck_iub, 40, 60, '42'))
	assert !on.got.starts_with('ERR'), on.got
	// 2,400 letters: the first evaluations of the step fill its sites, the
	// first letter of a line may read the init literal's own record
	assert on.runs >= 2200, 'the kernel ran ${on.runs} of 2,400 draws (${on.bails} guards, ${on.builds} built)'
}

fn test_a_draw_answers_the_trees_text_at_every_guard() {
	// a table whose probabilities end below a draw (no letter: $first of none),
	// an int probability, a letter that is a number, a seed past int64's
	// product, a negative seed, a width of none, one letter a line
	for prog in [
		ck_draws("(('a', 0.27e0), ('c', 0.12e0))", 3, 20, '42'),
		ck_draws("(('a', 0.27e0), ('c', 1), ('g', 0.12e0))", 3, 20, '42'),
		ck_draws("(('a', 0.27e0), (7, 0.5e0), ('g', 0.5e0))", 3, 20, '42'),
		ck_draws(ck_iub, 3, 20, '9000000000000000000'),
		ck_draws(ck_iub, 3, 20, '-42'),
		ck_draws(ck_iub, 3, 0, '42'),
		ck_draws(ck_iub, 30, 1, '42'),
		ck_draws(ck_iub, 3, 20, '4.5e0'),
		ck_draws(ck_iub, 3, 20, '"x"'),
		// the table judged once a line (KScan): a row past its sixteen, a letter
		// that is a record or a number after rows a draw stops at, one first,
		// and a table of none
		ck_draws(ck_iub.replace("('Y', 0.02e0)", "('X', 0.004e0), ('Y', 0.004e0), ('Z', 0.012e0)"), 6, 60, '42'),
		ck_draws("(('a', 0.27e0), ('c', 0.12e0), ({k: 1}, 0.2e0), ('t', 0.6e0))", 6, 60, '42'),
		ck_draws("(('a', 0.27e0), ('c', 0.12e0), (7, 0.2e0), ('t', 0.6e0))", 6, 60, '42'),
		ck_draws("((7, 0.3e0), ('a', 0.7e0))", 6, 60, '42'),
		ck_draws("()", 6, 60, '42'),
	] {
		ck_both(prog)
	}
}

fn test_a_letter_of_fasta_costs_a_record_and_its_text() {
	if compiled_off_skip(@FN) {
		return
	}
	ck_run(ck_draws(ck_iub, 10, 60, '42'), true)
	small := ck_run(ck_draws(ck_iub, 100, 60, '42'), true)
	big := ck_run(ck_draws(ck_iub, 1100, 60, '42'), true)
	assert !big.got.starts_with('ERR'), big.got
	extra := if big.bytes > small.bytes { big.bytes - small.bytes } else { u64(0) }
	per := extra / 60_000
	eprintln('compiled_kernel_test: a letter of fasta allocates ${per} B (kernel runs ${big.runs})')
	// the step's record and the line's text so far (a 2-field record, a string
	// of 30 bytes on average); the tree made the draw's float, the
	// comprehension's answer and the call frames besides
	assert per <= ck_letter_bound, 'a letter allocated ${per} B (bound ${ck_letter_bound})'
}

const ck_letter_bound = 200

// A draw reads its table where the line's fold judged it: every letter after a
// line's first is answered from the fold's row of floats (g_kernel_scans), not
// by walking the table's pairs again. RED on f813da5c (the test does not build:
// no g_kernel_scans; a draw there asked the sequence's shape, each pair's name
// and each letter's kind at every letter — half of a letter's instructions).
fn test_a_draw_reads_its_table_once_a_line() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_draws(ck_iub, 40, 60, '42'))
	assert !on.got.starts_with('ERR'), on.got
	assert on.scans >= 2200, '${on.scans} of 2,400 draws read the judged table (${on.runs} kernel runs, ${on.bails} guards)'
	out, _ := ck_both(ck_draw_out + '[\$drawout "/dev/null" ${ck_iub} 40 60 42]')
	assert out.scans >= 2200, '${out.scans} of 2,400 draws read the judged table in a run that writes its lines'
}

// fasta as the game runs it (run.cx: `write`): the lines are handed to a step
// that writes each to a file, so the def that draws them runs as an effectful
// body (CRun.eff_ok). The draw's step holds no call: its kernel runs there too.
// RED on 74d7a7b3: site_kernel refused every effectful run (0 kernel runs).
const ck_draw_out = "[?lib 'cx-stdlib/io' as=io]\n" + '[?const im 139968]\n' +
	'[?def cumul (\$table)\n' +
	'  [?to-sequence [?zip [?drop 1 [?scan \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]\n' +
	'                      [?for [in \$row \$table] [yield [\$nth \$row 1]]]]]]\n' +
	'[?def drawstep (\$acc \$step \$table \$lines \$width \$seed)\n' +
	'  [?let [= \$rows [\$cumul \$table]]\n' +
	'    [?reduce [\$range 1 \$lines] [using [?fn (\$state \$at)\n' +
	'      [?let [= \$line [?reduce [\$range 1 \$width] [using [?fn (\$line \$_)\n' +
	'                       [?let [= \$s [% [+ [* \$line.seed 3877] 29573] \$im]] [= \$r [/ [cast \$s :float] [cast \$im :float]]]\n' +
	'                         {seed: \$s,\n' +
	'                          text: [\$concat \$line.text [\$first [?for [in (\$p, \$letter) \$rows] [where [> \$p \$r]] [take 1] [yield \$letter]]]]}]]]\n' +
	"                     [init {seed: \$state.seed, text: ''}]]]\n" +
	'        {acc: [\$step \$state.acc [\$concat \$line.text "\\n"]], seed: \$line.seed}]]]\n' +
	'      [init {acc: \$acc, seed: \$seed}]]]]\n' +
	'[?def drawout impure (\$path \$table \$lines \$width \$seed)\n' +
	'  [?let [= \$out [\$io:open \$path "w"]]\n' +
	'        [= \$end [\$drawstep null [?fn (\$_ \$line) [\$io:write-string \$out \$line]] \$table \$lines \$width \$seed]]\n' +
	'    [?do [\$io:close \$out] \$end.seed]]]\n'

fn test_a_draw_handed_to_a_writing_step_runs_its_kernel() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_draw_out + '[\$drawout "/dev/null" ${ck_iub} 40 60 42]')
	assert !on.got.starts_with('ERR'), on.got
	assert on.runs >= 2200, 'the kernel ran ${on.runs} of 2,400 draws in a run that writes its lines (${on.bails} guards, ${on.builds} built)'
}

// ── a [?loop] as a kernel: fannkuch-redux's flips ──
//
// flips (cx-core-code#297's time row): a [?loop] over a permutation and a
// count — the first item read, an int test, a [break] of the count or a
// [continue] with the def call whose body is the join of the reversed prefix
// and the rest. The loop is ONE kernel run a call: the names in registers, the
// join one operation, and from the second turn on the reversal written in the
// array the first turn made (the caller's is never written). RED on f813da5c:
// no kernel is built for a loop (0 runs; 4,412 instructions a flip turn
// against CPython's 1,779).
const ck_flips = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def fkflips (\$p)\n' + '  [?loop [= \$p \$p] [= \$flips 0]\n' +
	'    [?let [= \$first [\$array:get \$p 1]]\n' + '      [?if [= \$first 0]\n' +
	'        [then [break \$flips]]\n' +
	'        [else [continue [\$fkrev \$p [+ \$first 1]] [+ \$flips 1]]]]]]]\n' +
	'[?def fkrev (\$p \$len)\n' +
	'  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def fkperm () [?for-array [in \$i (9, 0, 2, 1, 10, 7, 8, 11, 5, 4, 3, 6)] [yield \$i]]]\n' +
	'[?def fkrun (\$p \$n) [?for [in \$k [\$range 1 \$n]] [yield [\$fkflips \$p]]]]\n' +
	'[?def fkheld (\$p \$n) [?for [in \$k [\$range 1 \$n]] [yield (\$p, [\$fkflips \$p], \$p)]]]\n'

fn test_flips_of_fannkuch_is_one_kernel_run_a_call() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_flips + '[\$sum [\$fkrun [\$fkperm] 200]]')
	assert on.got == '10400', on.got
	assert on.runs >= 190, 'the kernel ran ${on.runs} of 200 calls of flips (${on.bails} guards, ${on.builds} built)'
	// 52 turns a call: every reversal after the first in the run's own array
	assert on.inplace >= 190 * 51, '${on.inplace} reversals in place over ${on.runs} runs'
	// the first turn's copy is written in the array the call before ended
	// owning (the thread's spare): a call makes no array
	assert on.spare >= 180, '${on.spare} of ${on.runs} runs copied into the spare'
}

// flips in a module ([?lib]): its call of the def under it was compiled with no
// def of that name in the scope yet (CN.sbf) — a def's call all the same once
// the scope holds one, as the run asks. RED on wip e18e5b5b (the card program
// lowered no kernel for flips: 'a call form the kernel does not lower').
fn test_flips_in_a_module_calls_the_def_under_it() {
	if compiled_off_skip(@FN) {
		return
	}
	path := os.join_path(os.temp_dir(), 'ck_fk_${os.getpid()}_${time.now().unix_nano()}.cx')
	os.write_file(path, ck_flips.replace('[?def fkflips (', '[?def fkflips scope=public (').replace('[?def fkperm (',
		'[?def fkperm scope=public (')) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	on, _ := ck_both("[?lib '${path}' as=fk]\n" +
		'[\$sum [?for [in \$k [\$range 1 50]] [yield [\$fk:fkflips [\$fk:fkperm]]]]]')
	assert on.got == '2600', on.got
	assert on.runs >= 40, 'the kernel ran ${on.runs} of 50 calls of flips (${on.bails} guards, ${on.builds} built)'
}

fn test_flips_never_writes_an_array_someone_holds() {
	for prog in [
		// the caller's array read before and after every call
		ck_flips + '[\$fkheld [\$fkperm] 8]',
		// 0 first (no turn), one item, two
		ck_flips + '[\$fkrun [?for-array [in \$i (0, 2, 1)] [yield \$i]] 8]',
		ck_flips + '[\$fkrun [?for-array [in \$i (0)] [yield \$i]] 8]',
		ck_flips + '[\$fkheld [?for-array [in \$i (1, 0)] [yield \$i]] 8]',
		// a persistent vector (40 items) and an array at the packed bound
		ck_flips + '[\$fkheld [?for-array [in \$i [\$range 0 39]] [yield [% [+ \$i 7] 40]]] 6]',
		ck_flips + '[\$fkheld [?for-array [in \$i [\$range 0 31]] [yield [% [+ \$i 5] 32]]] 6]',
		ck_flips + '[\$fkheld [?for-array [in \$i [\$range 0 15]] [yield [% [+ \$i 3] 16]]] 6]',
		// two arrays in turn
		ck_flips + '[?for [in \$k [\$range 1 6]] [yield ([\$fkflips [\$fkperm]], [\$fkflips [?for-array [in \$i (3, 1, 0, 2)] [yield \$i]]])]]',
	] {
		on, _ := ck_both(prog)
		assert !on.got.starts_with('ERR'), on.got
	}
}

// A loop of ints alone is a kernel too; one that takes more turns than a
// kernel runs (kernel_loop_turns) leaves and the tree answers it.
const ck_upto = '[?def upto (\$n) [?loop [= \$k 0] [= \$acc 0]\n' +
	'  [?if [= \$k \$n] [then [break \$acc]] [else [continue [+ \$k 1] [+ \$acc \$k]]]]]]\n'

fn test_a_loop_of_ints_answers_the_trees_int() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_upto + '[?for [in \$i [\$range 1 8]] [yield [\$upto 100]]]')
	assert on.got.contains('4950'), on.got
	assert on.runs >= 5, 'the kernel ran ${on.runs} of 8 calls (${on.bails} guards, ${on.builds} built)'
	for prog in [
		ck_upto + '[?for [in \$i [\$range 1 4]] [yield [\$upto 200000]]]',
		ck_upto + '[?for [in \$i [\$range 1 6]] [yield [\$upto [* \$i 3]]]]',
		ck_upto + '[?for [in \$i [\$range 1 6]] [yield [\$upto 0]]]',
	] {
		ck_both(prog)
	}
}

// ── a def's [?if] with one arm a kernel: fannkuch-redux's tally leaf ──
//
// tally (cx-core-code#297's time row) is an [?if] on its depth: the leaf arm
// ([= $k 2]) is two flips calls — the second over the pair rotated — and a
// record of their difference and their larger; the other arm is the recursion.
// The leaf is ONE kernel run: both loops inlined (each [break] a jump with the
// count in a register), the rotation one join written in the thread's spare and
// owned by the loop it is handed to (reversed in place from its first turn),
// the record made of the two counts. A call of the other depth leaves by the
// test before anything is read and is no guard (it does not tire the kernel).
// RED on dddac71d: tally has no kernel ('a node the kernel does not lower
// (if_)'), so each leaf is two kernel runs of flips reached through the tree
// (~5,000 runs for 7 items against the 2,520 leaves).
const ck_tally = ck_flips + '[?def fkrot (\$p \$len \$d)\n' +
	'  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def fkcomb (\$tallies) {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]], most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]\n' +
	'[?def fktally (\$p \$k)\n' + '  [?if [= \$k 2]\n' +
	'    [then [?let [= \$even [\$fkflips \$p]] [= \$odd [\$fkflips [\$fkrot \$p 2 1]]]\n' +
	'            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]\n' +
	'    [else [\$fkcomb [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$fktally [\$fkrot \$p \$k \$d] [- \$k 1]]]]]]]]\n' +
	'[?def fkall (\$n) [\$fktally [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]] \$n]]\n' +
	'[?def fkleaves (\$p \$n) [?for [in \$j [\$range 1 \$n]] [yield (\$p, [\$fktally \$p 2], \$p)]]]\n'

fn test_the_leaf_of_tally_is_one_kernel_run() {
	if compiled_off_skip(@FN) {
		return
	}
	on, _ := ck_both(ck_tally + '[\$fkall 7]')
	assert on.got.contains('228') && on.got.contains('16'), on.got
	// 2,520 leaves: each one run (flips is no run of its own inside a leaf)
	assert on.runs >= 2400 && on.runs <= 2700, 'the kernel ran ${on.runs} times over 2,520 leaves (${on.bails} guards, ${on.builds} built)'
	// a call of another depth is no guard
	assert on.bails <= 16, '${on.bails} guards over ${on.runs} runs'
	// the rotated pair is the second loop's own from its first turn, and the
	// first loop's copy is written in the spare the leaf before left
	assert on.inplace > 0 && on.spare >= 2000, '${on.inplace} reversals in place, ${on.spare} copies into the spare over ${on.runs} runs'
}

fn test_the_leaf_of_tally_answers_the_trees_record_at_every_guard() {
	for prog in [
		ck_tally + '[\$fkall 2]',
		ck_tally + '[\$fkall 3]',
		ck_tally + '[\$fkall 5]',
		// the caller's array read before and after every leaf
		ck_tally + '[\$fkleaves [\$fkperm] 12]',
		ck_tally + '[\$fkleaves [?for-array [in \$i (1, 0)] [yield \$i]] 12]',
		ck_tally + '[\$fkleaves [?for-array [in \$i (0, 1, 2)] [yield \$i]] 12]',
		// a persistent vector, arrays at the packed bounds
		ck_tally + '[\$fkleaves [?for-array [in \$i [\$range 0 39]] [yield [% [+ \$i 7] 40]]] 12]',
		ck_tally + '[\$fkleaves [?for-array [in \$i [\$range 0 31]] [yield [% [+ \$i 5] 32]]] 12]',
		ck_tally + '[\$fkleaves [?for-array [in \$i [\$range 0 15]] [yield [% [+ \$i 3] 16]]] 12]',
		// a depth that is no plain int, and the other depth called alone
		ck_tally + '[?for [in \$j [\$range 1 12]] [yield [\$fktally [\$fkperm] 2.0e0]]]',
		ck_tally + '[?for [in \$j [\$range 1 12]] [yield [\$fktally [?for-array [in \$i (2, 0, 1)] [yield \$i]] 3]]]',
		// two arrays in turn (the spare of one size, then the other)
		ck_tally + '[?for [in \$j [\$range 1 12]] [yield ([\$fktally [\$fkperm] 2], [\$fktally [?for-array [in \$i (3, 1, 0, 2)] [yield \$i]] 2])]]',
	] {
		on, _ := ck_both(prog)
		assert !on.got.starts_with('ERR'), on.got
	}
}

// https://github.com/cx-home/cx-examples/issues/249 (n-body, interpreted, 'time
// within 2 %'). Since V 9dce43c01b (https://github.com/cx-home/v/issues/93)
// every store through a raw pointer index carries the write-barrier gate (the
// stop count read before and after the store, two range tests), and
// kernel_run paid it on every operation where it records nothing: n-body
// 2,000,000 read 5.40 s of user CPU against 4.65 s on the V commit before it
// (box-2 arm64, interpreted).
// (1) A kernel's node registers live in a stack block of the frame that runs
// it (C.alloca in kernel_exec and the folds) — a root the collector scans whole
// at every stop, never a heap object: the stores go through kreg_set.
// (2) A record's values are written after the barrier kernel_run makes by hand
// (vgc_wb_store_into on the block; none for a number over a number): the
// stores go through kblk_put, and V's gate there was a second barrier.
// Both carry @[vgc_no_wb]; a store written as nr[...] = ... or vp[...] = ...
// in the kernel's file would pay the gate again.
fn test_a_kernels_registers_and_record_values_are_stored_without_a_second_gate() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'compiled_kernel.v')) or { panic(err) }
	mut direct := []string{}
	for i, l in src.split_into_lines() {
		t := l.trim_space()
		if (t.starts_with('nr[') || t.starts_with('vp[')) && t.contains('] = ') {
			direct << '${i + 1}: ${t}'
		}
	}
	assert src.contains('@[inline; vgc_no_wb]\nfn kreg_set('), 'compiled_kernel.v has no kreg_set carrying @[vgc_no_wb]'
	assert src.contains('@[inline; vgc_no_wb]\nfn kblk_put('), 'compiled_kernel.v has no kblk_put carrying @[vgc_no_wb]'
	assert direct.len == 0, '${direct.len} register / record-value stores in compiled_kernel.v carry the gate: ${direct}'
	// every kblk_put follows a barrier made by hand: the block's
	// vgc_wb_store_into within the six lines before it
	lines := src.split_into_lines()
	for i, l in lines {
		if l.trim_space().starts_with('kblk_put(') {
			lo := if i > 6 { i - 6 } else { 0 }
			assert lines[lo..i].join('\n').contains('vgc_wb_store_into(voidptr(vp))'), 'line ${i + 1}: kblk_put with no barrier made by hand before it'
		}
	}
}
