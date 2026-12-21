module main

import os
import testenv

// native_fold_fuse_test.v — a def that only folds its list, called on a
// comprehension (https://github.com/cx-home/cx-private/issues/2120 S11a,
// piece P9). fannkuch-redux's combine is a record of a [$sum] of one field
// and a [$max] of another, each a [?for] over its one parameter; tally calls
// it on the [?for] of its children's tallies. Native code builds that list
// (a push a child, each child's record boxed), walks it twice and compacts
// the round's arena. Fused, the call is ONE loop — the comprehension's —
// whose yield's two fields fold into two accumulators, then the record over
// them: no list, no push, the round released as a sum's
// (CX_NATIVE_FOLD_FUSE=0 off). Answers: the walker's for every permutation
// of 7 and 5 (checksum 228 / 11, most 16 / 7), a min fold, a max fold, a
// sum-only fold over no item (0), a max fold over no item (the walker's
// answer for an empty max: the native leaves the run), and a def whose
// record also reads the list whole (not fused) — in both arms of the switch.
// The calls sit in defs a native unit runs (drive): a call made at the top
// level runs in the evaluator. Part 2: a fused loop takes no mark at its first
// turn; it reads the bump's cursor and marks only after a round that moved it
// (tally's carried rotation allocates nothing; its join fallback does). Part 3
// (S11c-2): in the arm whose carry is checked once before the loop, no cursor
// read, no lazy mark, no release.

const nff_program = "[?lib 'cx-stdlib/array' as=array]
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
[; a min fold and a sum fold over a record's fields ]
[?def spread (\$rs)
  {low: [\$min [?for [in \$r \$rs] [yield \$r.a]]], total: [\$sum [?for [in \$r \$rs] [yield [* \$r.a \$r.b]]]]}]
[?def sums (\$rs) {total: [\$sum [?for [in \$r \$rs] [yield \$r.a]]]}]
[?def tops (\$rs) {top: [\$max [?for [in \$r \$rs] [yield \$r.a]]]}]
[; the list read whole beside the folds: not fused ]
[?def counted (\$rs) {n: [\$count \$rs], total: [\$sum [?for [in \$r \$rs] [yield \$r.a]]]}]
[?def run (\$n)
  [?let [= \$start [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$t [\$tally \$start \$n]]
    (\$t.checksum, \$t.most)]]
[?def pairs (\$m)
  [?let [= \$s [\$spread [?for [in \$i [\$range 1 \$m]] [yield {a: [- 20 [* \$i 3]], b: \$i}]]]]
        [= \$z [\$sums [?for [in \$i [\$range 1 \$m]] [where [> \$i 100]] [yield {a: \$i, b: 0}]]]]
        [= \$x [\$tops [?for [in \$i [\$range 1 \$m]] [yield {a: [* \$i [- 5 \$i]], b: 0}]]]]
        [= \$c [\$counted [?for [in \$i [\$range 1 \$m]] [yield {a: \$i, b: 0}]]]]
    [+ [* \$s.low 100000000] [* \$s.total 100000] [* \$z.total 10000] [* \$x.top 1000] [* \$c.n 10] \$c.total]]]
[; pairs' calls inside a native unit (a top-level call of pairs runs in the evaluator) ]
[?def drive (\$n) [?for [in \$j [\$range 1 \$n]] [yield [\$pairs \$j]]]]
[?let [= \$a [\$run 7]] [= \$b [\$run 5]] [= \$d [\$drive 9]] (\$a, \$b, \$d)]
"

const nff_empty = "[?def tops (\$rs) {top: [\$max [?for [in \$r \$rs] [yield \$r.a]]]}]
[?def go (\$m) [?let [= \$t [\$tops [?for [in \$i [\$range 1 \$m]] [where [> \$i 100]] [yield {a: \$i, b: 0}]]]] \$t.top]]
[?def drive (\$n) [?for [in \$j [\$range 1 \$n]] [yield [\$go \$j]]]]
[?let [= \$d [\$drive 4]] \$d]
"

fn nff_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

// nff_kept: every kept generated C file under HOME's native cache, joined
fn nff_kept(home string) string {
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut all := ''
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(cdir, f)) or { '' }
		}
	}
	return all
}

// nff_answer: the run's answer lines (the native trace lines left out)
fn nff_answer(out string) string {
	return out.split_into_lines().filter(!it.starts_with('cx-')).join('\n').trim_space()
}

// nff_fused: the fused loops of SRC (from each '/* cxn fold fuse */' to its
// '/* cxn fold fuse end */'), and whether every one is closed
fn nff_fused(src string) ([]string, bool) {
	mut out := []string{}
	mut rest := src
	for {
		i := rest.index('/* cxn fold fuse */') or { break }
		tail := rest[i..]
		j := tail.index('/* cxn fold fuse end */') or { return out, false }
		out << tail[..j]
		rest = tail[j..]
	}
	return out, true
}

fn test_a_def_that_only_folds_its_list_is_one_loop_over_its_comprehension() {
	dir := os.join_path(os.temp_dir(), 'cx_nff_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'ff.cx')
	os.write_file(file, nff_program) or { panic(err) }
	walker := nff_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	assert nff_answer(walker.output).contains('228, 16'), walker.output
	efile := os.join_path(dir, 'empty.cx')
	os.write_file(efile, nff_empty) or { panic(err) }
	ewalker := nff_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', efile)
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	for arm in ['on', 'off'] {
		env := if arm == 'off' { 'CX_NATIVE_FOLD_FUSE=0' } else { '' }
		home := os.join_path(dir, 'h-${arm}')
		os.mkdir_all(home) or { panic(err) }
		native := nff_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1 ${env}',
			file)
		assert native.exit_code == walker.exit_code, 'exit ${native.exit_code} vs walker ${walker.exit_code} (${arm}): ${native.output}'
		lines := native.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively (${arm}): ${native.output}'
		assert nff_answer(native.output) == nff_answer(walker.output), 'native (${arm}) ${native.output} vs walker ${walker.output}'
		src := nff_kept(home)
		loops, closed := nff_fused(src)
		if arm == 'off' {
			assert loops.len == 0, 'the switch off still fuses ${loops.len} fold calls'
		} else {
			assert closed, 'a fused loop has no end mark'
			// tally's combine, spread, sums, tops: each fused (counted reads its list whole: not)
			for name in ['combine', 'spread', 'sums', 'tops'] {
				assert native.output.contains('call_d ${name} fuses its folds'), '${name} is not fused: ${native.output}'
			}
			assert !native.output.contains('call_d counted fuses'), 'counted reads its list whole, yet it is fused'
			assert loops.len >= 4, 'fused loops in the kept C: ${loops.len}\n${native.output}'
			for l in loops {
				assert !l.contains('cxn_push'), 'a fused loop still pushes an item:\n${l}'
			}
			// untraced (a self call's by-value record path is off under the
			// trace): tally's child record goes to stack words, no box a child
			qhome := os.join_path(dir, 'hq-${arm}')
			os.mkdir_all(qhome) or { panic(err) }
			quiet := nff_run('HOME=${os.quoted_path(qhome)} CX_NATIVE=sync CX_NATIVE_KEEP=1', file)
			assert quiet.exit_code == walker.exit_code, 'untraced exit ${quiet.exit_code}: ${quiet.output}'
			assert nff_answer(quiet.output) == nff_answer(walker.output), 'untraced native ${quiet.output} vs walker ${walker.output}'
			qloops, qclosed := nff_fused(nff_kept(qhome))
			assert qclosed && qloops.len >= 4, 'untraced fused loops: ${qloops.len}'
			mut boxed := 0
			mut stacked := 0
			for l in qloops {
				assert !l.contains('cxn_push'), 'an untraced fused loop still pushes an item:\n${l}'
				if l.contains('rp_ = (uint64_t*)cxn_alloc') {
					boxed++
				}
				if l.contains('/* cxn rec by value */') && l.contains('ro_ = (uint64_t)(uintptr_t)rs') {
					stacked++
				}
			}
			assert boxed == 0, '${boxed} fused loops still box a child\'s record'
			assert stacked >= 1, 'no fused loop reads tally\'s child record from stack words'
			// part 2: no mark at a fused loop's first turn — the bump's cursor is
			// read there, and a mark is taken only after a round that moved it
			mut lazy := 0
			for l in qloops {
				for ln in l.split_into_lines() {
					// a round mark (rm<k>); the release block's own probe (tm<k>)
					// runs only after a mark was taken
					if ln.contains('ctx->mark(ctx->arena, rm') {
						assert ln.contains('/* cxn fold fuse: lazy mark */'), 'a fused loop takes a mark at its first turn:\n${ln}'
						lazy++
					}
				}
			}
			assert lazy >= 1, 'no fused loop has its lazy mark (tally\'s join fallback allocates)'
			assert qloops.any(it.contains('/* cxn fold fuse: no round mark */')), 'no fused loop reads the bump at its first turn'
			// part 3 (S11c-2, https://github.com/cx-home/cx-private/issues/2120 addendum 8): tally's
			// node loop checks its carry once before the loop (S11c-1) — its turn holds no join
			// arm, and the by-value self call gives the callee's bump back, so that arm of the
			// fused loop reads no cursor, takes no lazy mark and releases nothing (red on
			// 1fa8f02e0: every turn tests 'arena)->cur != rc')
			hz := nff_kept(qhome).split('/* cxn rotate carry: entry */')
			assert hz.len >= 2, 'tally\'s node loop does not check its carry once before the loop (S11c-1)'
			for part in hz[1..] {
				fast := part.all_before('/* cxn rotate carry: entry end */')
				assert fast.contains('/* cxn rec by value */'), 'the hoisted arm makes no by-value self call:\n${fast}'
				assert !fast.contains('arena)->cur != ') && !fast.contains('/* cxn fold fuse: no round mark */'),
					'the allocation-free fused loop still tests the bump\'s cursor:\n${fast}'
				assert !fast.contains('lazy mark') && !fast.contains('ctx->release('), 'the allocation-free fused loop still marks or releases:\n${fast}'
			}
		}
		ehome := os.join_path(dir, 'he-${arm}')
		os.mkdir_all(ehome) or { panic(err) }
		enative := nff_run('HOME=${os.quoted_path(ehome)} CX_NATIVE=sync CX_NATIVE_KEEP=1 ${env}',
			efile)
		assert enative.exit_code == ewalker.exit_code, 'empty max: exit ${enative.exit_code} vs walker ${ewalker.exit_code} (${arm}): ${enative.output}'
		assert nff_answer(enative.output) == nff_answer(ewalker.output), 'empty max (${arm}): native ${enative.output} vs walker ${ewalker.output}'
	}
}
