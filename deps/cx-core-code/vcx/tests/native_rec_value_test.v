module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// native_rec_value_test.v — https://github.com/cx-home/cx-private/issues/2120
// S3 (small answers by value; on unless CX_NATIVE_REC_VALUE=0). The
// card's fannkuch-redux tally (below, without the game's [par]) calls itself
// for each child of a node and reads the {checksum, most} record it answers.
// Before the lever every such call went through ctx->mark, copied its two
// words out, ctx->release and allocated the record again (12!/2 times at 12),
// and the leaf's [$max ($even, $odd)] built a 2-item array for each pair. With
// the lever the self call gives the callee's garbage back in the open (the
// bump's cur / left saved and set back, no ctx->mark / ctx->release), its
// record read from the caller's stack words when its [?let] name is read by
// member only (P3's node loop), and [$max (a, b)] is a compare. The answers
// are the walker's, the off arm's code is the code before, and the run's peak
// stays inside cx-core-code#145's budget.

const rv_program = '
[?lib \'cx-stdlib/array\' as=array]

[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]],
                [\$array:subarray \$p 1 \$d],
                [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]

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

[?lib \'cx-stdlib/env\' as=env]
[?let [= \$n [\$str-to-int [\$nth [\$env:argv] 2]]] [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]] [= \$t [\$tally \$start \$n]]
  [?str "{\$t.checksum} {\$t.most}"]]
'

// the same game with P3's node loop (cx-private#2120 S4: a node's children
// walked by a [?loop] that carries the array and rotates it by one each
// turn): the self call is a [?let] value in a loop round, the record read
// by field into the loop's numbers
const rv_loop_program = '
[?lib \'cx-stdlib/array\' as=array]

[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]],
                [\$array:subarray \$p 1 \$d],
                [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]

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
    [else [?loop [= \$q \$p] [= \$d 0] [= \$sum 0] [= \$most 0]
            [?if [= \$d \$k]
              [then [break {checksum: \$sum, most: \$most}]]
              [else [?let [= \$t [\$tally \$q [- \$k 1]]]
                      [continue [\$rotate \$q \$k 1] [+ \$d 1] [+ \$sum \$t.checksum] [\$max (\$most, \$t.most)]]]]]]]]]

[?lib \'cx-stdlib/env\' as=env]
[?let [= \$n [\$str-to-int [\$nth [\$env:argv] 2]]] [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]] [= \$t [\$tally \$start \$n]]
  [?str "{\$t.checksum} {\$t.most}"]]
'

const rv_budget_bytes = i64(200_000_000)

struct RvRun {
	out  string
	srcs []string
}

// rv_run runs the program at N under ENV in a fresh HOME (an empty native
// cache, the generated C kept) and answers its output and the kept sources
fn rv_run(cx string, dir string, tag string, env string, n int) RvRun {
	return rv_run_prog(cx, dir, 'rv.cx', tag, env, n)
}

fn rv_run_prog(cx string, dir string, file string, tag string, env string, n int) RvRun {
	home := os.join_path(dir, 'home-${tag}')
	os.mkdir_all(home) or { panic(err) }
	prog := os.join_path(dir, file)
	res := os.execute('HOME=${os.quoted_path(home)} CX_NATIVE_KEEP=1 ${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${n}')
	assert res.exit_code == 0, '${tag}: cx failed: ${res.output}'
	mut srcs := []string{}
	cache := os.join_path(home, '.cache', 'cx-native')
	for f in os.walk_ext(cache, '.c') {
		srcs << os.read_file(f) or { '' }
	}
	return RvRun{
		out:  res.output.trim_space().trim("'")
		srcs: srcs
	}
}

// rv_self_unit: the kept unit that holds tally's self call (its C calls
// itself through cxn_s<k> under cxn_depth)
fn rv_self_unit(srcs []string) string {
	for s in srcs {
		if s.contains('cxn_push(') && (s.contains('rc_ = cxn_s') || s.contains('rc_ = cxn_main')) {
			return s
		}
	}
	return ''
}

fn test_rec_value_self_call_takes_no_mark_and_answers_the_walkers() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native tier is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_2120s3_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'rv.cx'), rv_program) or { panic(err) }
	// the walker's answers (no native code at all)
	w8 := rv_run(cx, dir, 'walk8', 'CX_NATIVE=0', 8)
	assert w8.out == '1616 22', w8.out
	// lever on (the default, no switch set): same answers at 8 and 10 (built on
	// the calling thread)
	on8 := rv_run(cx, dir, 'on8', 'CX_NATIVE=sync', 8)
	assert on8.out == w8.out, 'lever on at 8: ${on8.out} (walker ${w8.out})'
	on := rv_run(cx, dir, 'on', 'CX_NATIVE=sync', 10)
	assert on.out == '73196 38', on.out
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN: the runs so far
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0 && peak < rv_budget_bytes, 'lever on (n = 10) peaked at ${peak} B resident (budget ${rv_budget_bytes} B)'
	su := rv_self_unit(on.srcs)
	assert su != '', 'lever on: no kept unit with tally\'s self call (${on.srcs.len} sources)'
	// the self call that is the comprehension's yield takes no mark or release
	assert su.contains('/* cxn rec by value */'), 'lever on: the self call still marks the arena:\n${su}'
	assert !su.contains('ctx->mark(ctx->arena, mk_)'), 'lever on: a self call marks the arena'
	assert rv_byval_clean(su), 'lever on: a by-value call copies its answer across a release:\n${su}'
	// the leaf's [$max ($even, $odd)] is a compare: no 2-item array
	assert !su.contains('cxn_arr(ctx, 2)'), 'lever on: [\$max (\$even, \$odd)] still builds an array'
	assert su.contains('->cur = sc'), 'lever on: the bump is not set back after the call'
	// off arm (=0): the code before — the mark, the copy, the array
	for tag, env in {
		'off0': 'CX_NATIVE=sync CX_NATIVE_REC_VALUE=0'
	} {
		off := rv_run(cx, dir, tag, env, 10)
		assert off.out == on.out, '${tag}: ${off.out} (lever on ${on.out})'
		ou := rv_self_unit(off.srcs)
		assert ou != '', '${tag}: no kept unit with tally\'s self call'
		assert !ou.contains('/* cxn rec by value */'), '${tag}: the lever acted while off'
		assert ou.contains('ctx->mark(ctx->arena, mk_)'), '${tag}: the self call lost its mark'
		assert ou.contains('cxn_arr(ctx, 2)'), '${tag}: the 2-item array is gone while off'
	}
}

// rv_byval_clean: every by-value call site (the marker) runs the call and
// reads its answer where the callee wrote it — no copy across a release up to
// the end of the call's block. A one-off call whose answer is its function's
// own answer (main's [$tally $start $n] in a sibling) keeps its mark: it is
// in no round that gives anything back
fn rv_byval_clean(su string) bool {
	mut i := 0
	for {
		j := su.index_after('/* cxn rec by value */', i) or { break }
		e := su.index_after(' = ((uint64_t*)(uintptr_t)(ro_)); }', j) or { return false }
		seg := su[j..e]
		if seg.contains('rv_[') || seg.contains('ctx->release(') || seg.contains('ctx->mark(') {
			return false
		}
		i = e
	}
	return i > 0
}

// rv_rec_unit: the kept unit that holds tally's self call, whatever its shape
fn rv_rec_unit(srcs []string) string {
	for s in srcs {
		if s.contains('cxn_depth++; rc_ = cxn_s') || s.contains('cxn_depth++; rc_ = cxn_main') {
			return s
		}
	}
	return ''
}

fn test_rec_value_self_call_in_a_loop_round_takes_no_mark() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_2120s3l_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'rl.cx'), rv_loop_program) or { panic(err) }
	w8 := rv_run_prog(cx, dir, 'rl.cx', 'walk8', 'CX_NATIVE=0', 8)
	assert w8.out == '1616 22', w8.out
	on8 := rv_run_prog(cx, dir, 'rl.cx', 'on8', 'CX_NATIVE=sync', 8)
	assert on8.out == w8.out, 'loop shape, lever on at 8: ${on8.out} (walker ${w8.out})'
	on := rv_run_prog(cx, dir, 'rl.cx', 'on', 'CX_NATIVE=sync', 10)
	assert on.out == '73196 38', on.out
	su := rv_rec_unit(on.srcs)
	assert su != '', 'loop shape, lever on: no kept unit with tally\'s self call (${on.srcs.len} sources)'
	assert su.contains('/* cxn rec by value */'), 'loop shape, lever on: the self call still marks the arena:\n${su}'
	assert !su.contains('ctx->mark(ctx->arena, mk_)'), 'loop shape, lever on: a self call marks the arena'
	assert rv_byval_clean(su), 'loop shape, lever on: a by-value call copies its answer across a release'
	assert !su.contains('cxn_arr(ctx, 2)'), 'loop shape, lever on: a [\$max (a, b)] still builds an array'
	// the record read by member only sits in the caller's stack words
	assert su.contains('ro_ = (uint64_t)(uintptr_t)rs'), 'loop shape, lever on: the record is not read from the caller\'s stack words'
	// the callee's garbage goes back in the open: the bump set back after the call
	assert su.contains('->cur = sc'), 'loop shape, lever on: the bump is not set back after the call'
	// S9 (CX_NATIVE_LEAF_OPEN, on by default): the node loop's turns give
	// their garbage back themselves (the by-value call, the rotation in place),
	// so no loop of the unit takes a mark at its entry; =0 keeps the node
	// loop's entry mark
	assert !su.contains('\n  ctx->mark(ctx->arena, lm'), 'loop shape, S9 on: a loop still takes its mark at the entry:\n${su}'
	lo := rv_run_prog(cx, dir, 'rl.cx', 'leaf0', 'CX_NATIVE=sync CX_NATIVE_LEAF_OPEN=0', 10)
	assert lo.out == on.out, 'loop shape, CX_NATIVE_LEAF_OPEN=0: ${lo.out} (on ${on.out})'
	lu := rv_rec_unit(lo.srcs)
	assert lu.contains('\n  ctx->mark(ctx->arena, lm'), 'loop shape, CX_NATIVE_LEAF_OPEN=0: the node loop lost its entry mark'
	off := rv_run_prog(cx, dir, 'rl.cx', 'off', 'CX_NATIVE=sync CX_NATIVE_REC_VALUE=0', 10)
	assert off.out == on.out, 'loop shape, off: ${off.out} (lever on ${on.out})'
	ou := rv_rec_unit(off.srcs)
	assert ou != '' && !ou.contains('/* cxn rec by value */'), 'loop shape, off: the lever acted while off'
	assert ou.contains('ctx->mark(ctx->arena, mk_)'), 'loop shape, off: the self call lost its mark'
	assert ou.contains('cxn_arr(ctx, 2)'), 'loop shape, off: the 2-item array is gone while off'
}
