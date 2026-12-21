module main

import os
import testenv

// native_loop_inplace_test.v — a [?loop] name whose next value is a join of
// slices of itself is rearranged where it lies
// (https://github.com/cx-home/cx-private/issues/2120 S1). fannkuch-redux's
// flips hands $p `[$reversed-prefix $p [+ $first 1]]` every round: a new
// array (cxn_arr), the prefix copied backwards and the rest by memcpy, and
// the loop's carry copying it out and back past the release — 49 % of the
// port's gap to the twin, which reverses the prefix in place. With the lever
// the first rearrangement makes the loop's own array (the join as before:
// the caller's array is never written) and every later turn swaps the
// prefix in that array, no allocation and no copy: the generated loop
// carries the in-place arm, which holds neither cxn_arr nor memcpy. A
// rotation carried by a loop (the port's S4 shape) is a save and a move.
// Answers: the walker's, for flips of every permutation of 7 (the
// checksum and the most flips), the caller's array after the call, a loop
// that reads the old value after the join, one that makes the same join
// outside its [continue] value (both left to the join as before),
// and with the switch off (CX_NATIVE_LOOP_INPLACE=0), which generates no
// in-place arm.

const nli_program = "[?lib 'cx-stdlib/array' as=array]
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
[?def combine (\$tallies)
  {checksum: [\$sum [?for [in \$t \$tallies] [yield \$t.checksum]]],
   most: [\$max [?for [in \$t \$tallies] [yield \$t.most]]]}]
[?def tally (\$p \$k)
  [?if [= \$k 2]
    [then [?let [= \$even [\$flips \$p]] [= \$odd [\$flips [\$rotate \$p 2 1]]]
            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]
    [else [\$combine [?for [in \$d [\$range 0 [- \$k 1]]] [yield [\$tally [\$rotate \$p \$k \$d] [- \$k 1]]]]]]]]
[; the port's S4 shape: a node's children by a loop that carries the rotation, its own call reading the array ]
[?def tally-c (\$p \$k)
  [?if [= \$k 2]
    [then [?let [= \$even [\$flips \$p]] [= \$odd [\$flips [\$rotate \$p 2 1]]]
            {checksum: [- \$even \$odd], most: [\$max (\$even, \$odd)]}]]
    [else [?loop [= \$q \$p] [= \$d 0] [= \$sum 0] [= \$most 0]
            [?if [= \$d \$k]
              [then [break {checksum: \$sum, most: \$most}]]
              [else [?let [= \$t [\$tally-c \$q [- \$k 1]]]
                      [continue [\$rotate \$q \$k 1] [+ \$d 1] [+ \$sum \$t.checksum] [\$max (\$most, \$t.most)]]]]]]]]]
[; a rotation the loop carries: the first K items rotated left by one a turn ]
[?def rots (\$p \$k)
  [?loop [= \$acc 0] [= \$d 0] [= \$q \$p]
    [?if [= \$d [* 2 \$k]]
      [then [break [+ [* \$acc 100] [+ [\$array:get \$q 1] [* 10 [\$array:get \$q [\$count \$q]]]]]]]
      [else [continue [+ [* \$acc 7] [\$array:get \$q 1]] [+ \$d 1] [\$rotate \$q \$k 1]]]]]]
[; the old value read after the join: the join as before ]
[?def keeps (\$p)
  [?loop [= \$p \$p] [= \$old \$p] [= \$n 0]
    [?if [= \$n 3]
      [then [break [+ [* 10 [\$array:get \$p 1]] [\$array:get \$old 1]]]]
      [else [continue [\$reversed-prefix \$p 3] \$p [+ \$n 1]]]]]]
[; the same join made outside the [continue] value too: the join as before ]
[?def twice (\$p)
  [?loop [= \$acc 0] [= \$n 0] [= \$p \$p]
    [?if [= \$n 4]
      [then [break \$acc]]
      [else [?let [= \$x [\$reversed-prefix \$p 2]]
              [continue [+ [* \$acc 10] [\$array:get \$x 1]] [+ \$n 1] [\$reversed-prefix \$p 3]]]]]]]
[; a new array the caller reads again: not the loop's own at the start ]
[?def kept (\$p)
  [?let [= \$r [\$rotate \$p 6 1]] [= \$f [\$flips \$r]] (\$f, \$r)]]
[?def run (\$n)
  [?let [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$t [\$combine [?for [in \$b [\$range 0 [- \$n 1]]] [yield [\$tally [\$rotate \$start \$n \$b] [- \$n 1]]]]]]
        [= \$a [?for-array [in \$i (3, 1, 0, 2, 5, 4)] [yield \$i]]]
        [= \$f [\$flips \$a]]
        [= \$c [\$tally-c \$start \$n]]
    (\$t.checksum, \$t.most, \$f, \$a, [\$rots \$a 4], [\$rots \$a 6], [\$keeps \$a], [\$twice \$a], [\$kept \$a], \$c.checksum, \$c.most, \$start)]]
[?for [in \$n (7, 6)] [yield [\$run \$n]]]
"

fn nli_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

// nli_kept: every kept generated C file under HOME's native cache, joined
fn nli_kept(home string) string {
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut all := ''
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(cdir, f)) or { '' }
		}
	}
	return all
}

fn test_a_loop_rearranges_its_own_array_in_place_with_the_walkers_answer() {
	dir := os.join_path(os.temp_dir(), 'cx_nli_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'li.cx')
	os.write_file(file, nli_program) or { panic(err) }
	walker := nli_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	// fannkuch-redux 7: checksum 228, most flips 16; the caller's array unchanged
	assert walker.output.contains('228, 16,') && walker.output.contains('[3, 1, 0, 2, 5, 4]'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['1', '0'] {
		home := os.join_path(dir, 'h${arm}')
		os.mkdir_all(home) or { panic(err) }
		native := nli_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 CX_NATIVE_LOOP_INPLACE=${arm}',
			file)
		assert native.exit_code == 0, native.output
		lines := native.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively (switch ${arm}): ${native.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native (switch ${arm}) ${native.output} vs walker ${walker.output}'
		src := nli_kept(home)
		assert src.contains('/* cxn join-slices */'), 'no generated join (switch ${arm}): ${native.output}'
		marks := src.count('/* cxn loop in-place */')
		if arm == '0' {
			assert marks == 0, 'the switch off still generates ${marks} in-place arms'
			continue
		}
		// flips' loop (inlined in tally, twice, and in run), tally-c's node loop and rots' loop; never keeps'
		// the odd leaf's [\$flips [\$rotate \$p 2 1]]: a new array nothing else reads, owned from the start
		assert src.contains('/* cxn loop in-place own start */'), 'no loop owns its new start array: ${native.output}'
		assert marks >= 3, 'the loops do not rearrange in place (${marks} in-place arms): ${native.output}'
		// flips' loop allocates nothing else: a round in place skips the loop's carry (lg<k> = 1)
		assert src.split_into_lines().any(it.trim_space().starts_with('int lg') && it.ends_with(' = 1;')), 'no in-place loop skips its carry'
		// the even leaf's [\$flips \$p]: the caller's array copied once to a stack block, and the loop
		// (a number and an array in place, nothing else allocated) takes no mark (lz<k> = 1)
		assert src.contains('/* cxn loop in-place stack start */'), 'no loop copies its start to a stack block'
		assert src.split_into_lines().any(it.trim_space().starts_with('int lz') && it.ends_with(' = 1;')), 'every in-place loop still takes its mark'
		// the in-place arms (up to the join as before) allocate nothing and copy with no memcpy
		for part in src.split('/* cxn loop in-place */')[1..] {
			arm_text := part.all_before('  else {\n')
			assert !arm_text.contains('cxn_arr') && !arm_text.contains('memcpy'), 'an in-place arm allocates or copies:\n${arm_text}'
		}
	}
}
