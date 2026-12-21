module main

import os
import testenv

// native_rotate_carry_test.v — the carried rotation of a counted [?for]
// (https://github.com/cx-home/cx-private/issues/2120 S11b, piece P10).
// fannkuch-redux's pre-issue tally walks a node's children as
// [?for [in $d [$range 0 [- $k 1]]] [yield [$tally [$rotate $p $k $d] [- $k 1]]]]:
// each turn a fresh rotation of the node's array by d, a join of three slices
// in the arena. p and k are not bound in the loop and the call (a recursion
// whose answer holds no array) keeps nothing, so turn d's array is turn
// d - 1's rotated left by one over its first k items: the native code keeps
// it in a stack block — one rotated copy where the run of d's starts (d = 0,
// or any d that does not follow the last), then k moves a turn — and hands
// the block to the call (CX_NATIVE_ROTATE_CARRY=0: the join as before).
// Answers: the walker's, for every permutation of 7 and 6, for a loop from 1
// (its first turn copies), K past the count, a d past k - 1, a decreasing
// range, and a callee whose answer holds the array (no carry: it would keep
// the block); in both arms of the switch.

const nrc_program = "[?lib 'cx-stdlib/array' as=array]
[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def flips (\$p)
  [?loop [= \$p \$p] [= \$flips 0]
    [?let [= \$first [\$array:get \$p 1]]
      [?if [= \$first 0]
        [then [break \$flips]]
        [else [continue [\$reversed-prefix \$p [+ \$first 1]] [+ \$flips 1]]]]]]]
[?def reversed-prefix (\$p \$len)
  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def combine (\$tallies)
  {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]],
   most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]
[?def tally (\$p \$k)
  [?if [= \$k 2]
    [then [?let [= \$even [\$flips \$p]] [= \$odd [\$flips [\$rotate \$p 2 1]]]
            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]
    [else [\$combine [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tally [\$rotate \$p \$k \$d] [- \$k 1]]]]]]]]
[; the rotations' signature: a number of the first two items and the last, over d from LO ]
[?def sig (\$p \$k \$lo)
  [?if [<= \$k 1]
    [then {s: 0, n: 0}]
    [else [\$combine2 [?for [in \$d [\$range \$lo [- \$k 1]]] [yield [\$sig [\$rotate \$p \$k \$d] [- \$k 1] \$lo]]] \$p]]]]
[; d up to k: the last turn's rotation by k is the array itself ]
[?def sigk (\$p \$k)
  [?if [<= \$k 1]
    [then {s: 0, n: 0}]
    [else [\$combine2 [?for [in \$d [\$range 0 \$k]] [yield [\$sigk [\$rotate \$p \$k \$d] [- \$k 1]]]] \$p]]]]
[; a decreasing range: no turn ]
[?def sigd (\$p \$k)
  [\$combine2 [?for [in \$d [\$range [- \$k 1] 0 ]] [yield [\$sigd [\$rotate \$p \$k \$d] [- \$k 1]]]] \$p]]
[?def combine2 (\$rs \$p)
  {s: [+ [\$sum [?for [in \$r \$rs] [yield \$r.s]]] [+ [* 100 [\$array:get \$p 1]] [+ [* 10 [\$array:get \$p 2]] [\$array:get \$p [\$count \$p]]]]],
   n: [+ 1 [\$sum [?for [in \$r \$rs] [yield \$r.n]]]]}]
[; a callee whose answer holds the array it was given ]
[?def keep (\$p \$k)
  [?if [<= \$k 1]
    [then \$p]
    [else [?for-array [in \$d [\$range 0 [- \$k 1]]] [yield [\$array:get [\$keep [\$rotate \$p \$k \$d] [- \$k 1]] 1]]]]]]
[?def arr (\$xs) [?for-array [in \$i \$xs] [yield \$i]]]
[?def run (\$n)
  [?let [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$t [\$tally \$start \$n]]
    (\$t.checksum, \$t.most, \$start)]]
([\$run 7], [\$run 6],
 [\$sig [\$arr (3, 1, 0, 2, 5, 4, 7, 6)] 6 0], [\$sig [\$arr (3, 1, 0, 2, 5, 4, 7, 6)] 6 1],
 [\$sigk [\$arr (3, 1, 0, 2, 5, 4, 7)] 5], [\$sigd [\$arr (3, 1, 0, 2, 5)] 3],
 [\$keep [\$arr (4, 3, 2, 1, 0)] 4])
"

fn nrc_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

// nrc_kept: every kept generated C file under HOME's native cache, joined
fn nrc_kept(home string) string {
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut all := ''
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(cdir, f)) or { '' }
		}
	}
	return all
}

// nrc_answer: the run's answer lines (the native trace lines left out)
fn nrc_answer(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

fn test_a_counted_for_carries_the_rotation_by_d_in_a_stack_block() {
	dir := os.join_path(os.temp_dir(), 'cx_nrc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'rc.cx')
	os.write_file(file, nrc_program) or { panic(err) }
	walker := nrc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('228, 16,'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['on', 'carry0'] {
		env := if arm == 'carry0' { 'CX_NATIVE_ROTATE_CARRY=0' } else { '' }
		home := os.join_path(dir, 'h-${arm}')
		os.mkdir_all(home) or { panic(err) }
		native := nrc_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 ${env}',
			file)
		assert native.exit_code == 0, 'exit ${native.exit_code} (${arm}): ${native.output}'
		lines := native.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively (${arm}): ${native.output}'
		assert nrc_answer(native.output) == nrc_answer(walker.output), 'native (${arm}) ${native.output} vs walker ${walker.output}'
		src := nrc_kept(home)
		if arm == 'carry0' {
			assert !src.contains('cxn rotate carry'), 'CX_NATIVE_ROTATE_CARRY=0 still carries a rotation'
			continue
		}
		// tally and sig carry their rotation by d; keep's answer may hold the array: never carried
		parts := src.split('/* cxn rotate carry */')
		assert parts.len >= 3, 'tally\'s and sig\'s [\$rotate \$p \$k \$d] are not carried (${parts.len - 1}): ${native.output}'
		for part in parts[1..] {
			fast := part.all_before('/* cxn rotate carry end */')
			// the turn that follows the last: k moves in the block, nothing allocated, no join
			turn := fast.all_after('/* cxn rotate carry: turn */').all_before('/* cxn rotate carry: copy */')
			assert turn.len > 0, 'the carry holds no rotate-by-one turn:\n${fast}'
			assert !turn.contains('cxn_arr') && !turn.contains('cxn_alloc') && !turn.contains('memcpy'),
				'the carried turn allocates or copies:\n${turn}'
			// the carried arm hands a stack block, never an arena array
			assert fast.contains('rcb'), 'the carry uses no stack block:\n${fast}'
			assert !fast.all_before('} else {').contains('cxn_arr'), 'the carried arm allocates:\n${fast}'
		}
		// keep: its self call's answer holds the array — its rotation is the join as before
		assert src.count('/* cxn rotate carry */') == src.count('/* cxn rotate carry end */')
	}
}

// S11c-1 (https://github.com/cx-home/cx-private/issues/2120 addendum 8, piece P11): a counted
// [?for] from 0 by 1 over at most k turns ([$range 0 [- $k 1]]) whose carried rotation's p and k
// are fixed in the frame checks 1 <= k <= n <= 64 ONCE before the loop and copies p into the
// stack block once (the rotation by 0); a turn with d > 0 rotates its first k items left by one
// with no guard and no bookkeeping (no rce / rcp / rck / rcd / rco), and no join arm is left in
// the turn — an entry check that fails runs the whole loop as before (the join). Red on
// 1fa8f02e0: every turn tests 'rce == rcf'. wide's array of 70 items fails the entry check.
const nrc_hoist_program = "[?lib 'cx-stdlib/array' as=array]
[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def combine (\$tallies)
  {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]],
   most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]
[?def tally (\$p \$k)
  [?if [= \$k 2]
    [then [?let [= \$a [\$array:get \$p 1]] [= \$b [\$array:get \$p 2]]
            {checksum: [- [* 10 \$a] \$b], most: [\$max (\$a, \$b)]}]]
    [else [\$combine [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tally [\$rotate \$p \$k \$d] [- \$k 1]]]]]]]]
[?def wide (\$p \$k)
  [?if [<= \$k 1]
    [then [\$array:get \$p 1]]
    [else [\$sum [?for [in \$d [\$range 0 [- \$k 1]]] [yield [* [+ \$d 1] [\$wide [\$rotate \$p \$k \$d] [- \$k 1]]]]]]]]]
[?def run (\$n)
  [?let [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$t [\$tally \$start \$n]]
    (\$t.checksum, \$t.most)]]
([\$run 7], [\$run 5], [\$wide [?for-array [in \$i [\$range 0 69]] [yield [* 3 \$i]]] 4])
"

fn test_a_counted_for_from_0_checks_the_carry_once_before_the_loop() {
	dir := os.join_path(os.temp_dir(), 'cx_nrch_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'rch.cx')
	os.write_file(file, nrc_hoist_program) or { panic(err) }
	walker := nrc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	for arm in ['on', 'carry0'] {
		env := if arm == 'carry0' { 'CX_NATIVE_ROTATE_CARRY=0' } else { '' }
		home := os.join_path(dir, 'h-${arm}')
		os.mkdir_all(home) or { panic(err) }
		native := nrc_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 ${env}',
			file)
		assert native.exit_code == 0, 'exit ${native.exit_code} (${arm}): ${native.output}'
		assert nrc_answer(native.output) == nrc_answer(walker.output), 'native (${arm}) ${native.output} vs walker ${walker.output}'
		src := nrc_kept(home)
		if arm == 'carry0' {
			assert !src.contains('cxn rotate carry'), 'CX_NATIVE_ROTATE_CARRY=0 still carries a rotation'
			continue
		}
		// tally's and wide's loops: the check and the copy once before the loop
		parts := src.split('/* cxn rotate carry: entry */')
		assert parts.len >= 2, 'no counted [?for] checks its carry once before the loop (S11c-1)'
		for part in parts[1..] {
			fast := part.all_before('/* cxn rotate carry: entry end */')
			// the turn: no per-turn guard or bookkeeping, no join, nothing allocated
			assert !fast.contains('rce') && !fast.contains('rcd') && !fast.contains('rco'), 'the hoisted loop still guards each turn:\n${fast}'
			// the turn (from its head's rotation on) holds no join arm; a [\$sum]'s empty
			// output collection made before the loop (wide) is not one
			turn := fast.all_after('/* cxn rotate carry: hoisted turn */')
			assert turn.len < fast.len, 'the hoisted loop rotates nowhere at its head:\n${fast}'
			assert !turn.contains('cxn_arr') && !turn.contains('join-slices'), 'the hoisted loop still holds a join arm:\n${turn}'
		}
	}
}
