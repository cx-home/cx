module main

import os
import testenv

// native_loop_bound_test.v — the item bound and the last turn of an in-place
// loop (https://github.com/cx-home/cx-private/issues/2120 addendum 3, S6 + S7).
// An in-place loop of S1 only rearranges its array, so when every item is
// below the array's count where the loop takes its buffer it is so every
// turn: flips' turn then needs no range test, no cut and no overflow test on
// first + 1 (S6, CX_NATIVE_LOOP_BOUND=0 off). The bound is proved once, in
// the stack-start copy (the even leaf: taken only at the first reversal — a
// first item 0 answers the count with no copy) and in a pass over an own
// start (the odd leaf's [\$rotate \$p 2 1]); a start that fails it runs the
// loop as before for the whole loop. flips answers only the count, so the
// exit test is read through the reversal — the new first item is the old
// item at first + 1 — and the last reversal is not done (S7,
// CX_NATIVE_LOOP_LAST=0 off); a loop whose answer IS the array keeps its
// last reversal. Answers: the walker's, for every permutation of 7 (checksum
// 228, most 16), for starts with an item at or past the count and a
// negative one (error values: the native leaves the run), for a start whose
// out-of-bound item the walker never reaches, and for the array-answering
// loop; in every arm of the two switches. The node loop of tally (and a
// loop carrying the rotation, K at, under and past the count) rotates its
// first K items by one with no guard once 1 <= K <= count is proved at its
// entry (addendum 5; CX_NATIVE_LOOP_BOUND=0 off). A start the loop owns from
// a fresh join has its bound tested by the join's own copy loops — no
// second pass (S10, addendum 7).

const nlb_program = "[?lib 'cx-stdlib/array' as=array]
[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def reversed-prefix (\$p \$len)
  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def flips (\$p)
  [?loop [= \$p \$p] [= \$flips 0]
    [?let [= \$first [\$array:get \$p 1]]
      [?if [= \$first 0]
        [then [break \$flips]]
        [else [continue [\$reversed-prefix \$p [+ \$first 1]] [+ \$flips 1]]]]]]]
[; the same loop answering the array: its last reversal is read ]
[?def flipped (\$p)
  [?loop [= \$p \$p] [= \$n 0]
    [?let [= \$first [\$array:get \$p 1]]
      [?if [= \$first 0]
        [then [break \$p]]
        [else [continue [\$reversed-prefix \$p [+ \$first 1]] [+ \$n 1]]]]]]]
[?def tally (\$p \$k)
  [?if [= \$k 2]
    [then [?let [= \$even [\$flips \$p]] [= \$odd [\$flips [\$rotate \$p 2 1]]]
            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]
    [else [?loop [= \$q \$p] [= \$d 0] [= \$sum 0] [= \$most 0]
            [?if [= \$d \$k]
              [then [break {checksum: \$sum, most: \$most}]]
              [else [?let [= \$t [\$tally \$q [- \$k 1]]]
                      [continue [\$rotate \$q \$k 1] [+ \$d 1] [+ \$sum \$t.checksum] [\$max (\$most, \$t.most)]]]]]]]]]
[; a loop carrying a rotation of its first K items by one: K past the count fails the bound ]
[?def rots (\$p \$k)
  [?loop [= \$acc 0] [= \$d 0] [= \$q \$p]
    [?if [= \$d [* 2 \$k]]
      [then [break [+ [* \$acc 100] [+ [\$array:get \$q 1] [* 10 [\$array:get \$q [\$count \$q]]]]]]]
      [else [continue [+ [* \$acc 7] [\$array:get \$q 1]] [+ \$d 1] [\$rotate \$q \$k 1]]]]]]
[?def arr (\$xs) [?for-array [in \$i \$xs] [yield \$i]]]
[?def run (\$n)
  [?let [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$t [\$tally \$start \$n]]
    (\$t.checksum, \$t.most, \$start)]]
([\$run 7], [\$run 5],
 [\$flips [\$arr (0, 1, 2)]], [\$flips [\$arr (1, 0, 2)]], [\$flips [\$arr (3, 1, 0, 2)]],
 [\$flips [\$arr (1, 0, 9)]], [\$flips [\$arr (2, 0, 1, 7)]],
 [\$flips [\$arr (3, 0, 1)]], [\$flips [\$arr (5, 1, 0, 2)]], [\$flips [\$arr (-2, 0, 1)]],
 [\$flipped [\$arr (3, 1, 0, 2)]], [\$flipped [\$arr (2, 0, 1)]],
 [\$rots [\$arr (3, 1, 0, 2, 5, 4)] 4], [\$rots [\$arr (3, 1, 0, 2, 5, 4)] 6], [\$rots [\$arr (3, 1, 0, 2, 5, 4)] 1], [\$rots [\$arr (3, 1, 0, 2, 5, 4)] 7])
"

fn nlb_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

// nlb_kept: every kept generated C file under HOME's native cache, joined
fn nlb_kept(home string) string {
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut all := ''
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(cdir, f)) or { '' }
		}
	}
	return all
}

// nlb_answer: the run's answer lines (the native trace lines left out)
fn nlb_answer(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

fn test_an_in_place_loop_proves_its_item_bound_once_and_skips_the_last_reversal() {
	dir := os.join_path(os.temp_dir(), 'cx_nlb_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'lb.cx')
	os.write_file(file, nlb_program) or { panic(err) }
	walker := nlb_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	// the error values of the bad starts make the run's exit 1: the answer is compared
	assert walker.output.contains('228, 16,'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['on', 'bound0', 'last0', 'inplace0'] {
		env := match arm {
			'bound0' { 'CX_NATIVE_LOOP_BOUND=0' }
			'last0' { 'CX_NATIVE_LOOP_LAST=0' }
			'inplace0' { 'CX_NATIVE_LOOP_INPLACE=0' }
			else { '' }
		}
		home := os.join_path(dir, 'h-${arm}')
		os.mkdir_all(home) or { panic(err) }
		native := nlb_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 ${env}',
			file)
		assert native.exit_code == walker.exit_code, 'exit ${native.exit_code} vs walker ${walker.exit_code} (${arm}): ${native.output}'
		lines := native.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively (${arm}): ${native.output}'
		assert nlb_answer(native.output) == nlb_answer(walker.output), 'native (${arm}) ${native.output} vs walker ${walker.output}'
		src := nlb_kept(home)
		marks := src.count('/* cxn loop bound */')
		if arm in ['bound0', 'inplace0'] {
			assert marks == 0, 'the switch off (${arm}) still generates ${marks} bound loops'
			assert !src.contains('cxn loop bound: rotate'), 'the switch off (${arm}) still rotates under the bound'
			assert !src.contains('cxn join bound'), 'the switch off (${arm}) still tests the bound in a join'
			assert !src.contains('cxn join-slices: stack block'), 'the switch off (${arm}) still writes a join into a stack block'
			continue
		}
		// flips' loop (inlined in tally and at the top): the bound proved where the loop takes its
		// buffer — the even leaf's stack-start copy and the odd leaf's own start
		assert marks >= 2, 'flips\' loops prove no item bound (${marks}): ${native.output}'
		assert src.contains('/* cxn loop bound: stack start */'), 'the stack-start copy proves no bound'
		assert src.contains('/* cxn loop bound: own start */'), 'the own start proves no bound'
		// S10 (addendum 7): the odd leaf's start is [\$rotate \$p 2 1], a fresh join — its copy loops test
		// the bound as they copy, and the own start reads it with no second pass over the array
		assert src.contains('/* cxn join bound */'), 'no fresh join tests the item bound as it copies'
		assert src.contains('/* cxn loop bound: own start from the join */'), 'the own start still makes a second pass over its join\'s array'
		// S10 part 2: that join writes the loop's start into the loop's stack block (count <= 64), no arena array
		assert src.contains('/* cxn join-slices: stack block */'), 'the own start\'s join still allocates its array in the arena'
		// the node loop's rotation by one (tally, rots): 1 <= K <= count proved at the entry, no guard in the turn
		assert src.contains('/* cxn loop bound: rotate start */'), 'no rotation loop proves its bound at the entry'
		rparts := src.split('/* cxn loop bound: rotate */')
		assert rparts.len >= 3, 'tally\'s node loop and rots do not rotate under the bound (${rparts.len - 1})'
		for part in rparts[1..] {
			fast := part.all_before('  } else {')
			assert !fast.contains('->n') && !fast.contains('cxn_add_ovf') && !fast.contains('cxn_sub_ovf')
				&& !fast.contains('cxn_arr'), 'the bound rotation tests, cuts or allocates:\n${fast}'
		}
		// never the loop answering the array: one bound loop per flips copy, flipped keeps the loop as before
		for part in src.split('/* cxn loop bound */')[1..] {
			turn := part.all_before('/* cxn loop bound end */')
			// S6: no length read in the turn (no range test, no cut), nothing allocated or copied
			assert !turn.contains('->n'), 'the bound turn reads the length:\n${turn}'
			assert !turn.contains('cxn_arr') && !turn.contains('memcpy'), 'the bound turn allocates or copies:\n${turn}'
			swap := turn.index('for (int64_t i_') or { -1 }
			assert swap > 0, 'the bound turn holds no reversal:\n${turn}'
			last := turn.index('/* cxn loop last */') or { -1 }
			if arm == 'last0' {
				assert last < 0, 'CX_NATIVE_LOOP_LAST=0 still skips the last reversal:\n${turn}'
			} else {
				// S7: the exit test read through the reversal, before the swap loop
				assert last > 0 && last < swap, 'the exit test is not read before the reversal:\n${turn}'
			}
		}
	}
}
