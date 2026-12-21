module main

import os
import testenv

// set_contains_cost_margin_test.v — cx-core-code#276: the cost row
// set-contains-gap269-builtin-call-cost (stdlib/set.cxd: a [where [not
// [$set:contains $s $n]]] filter over 200,000 items costs at most 1.5x the same
// filter on [= $n 7], each the least of three runs) failed the first make check
// of a fresh kit and passed its re-run. The bound had no margin: on box-2 the
// ratio read 1.41-1.46 idle and 1.48-1.52 beside the check's own parallel
// jobs — contention slowed the membership call (a call frame, two meta_unwrap
// calls, the map payload's accessor) more than the inlined compare. This test
// reads the row's two timings under that load (a busy loop per job of the
// check, VJOBS 14) and judges every run, none retried: the call must hold the
// bound with the box busy, not only alone.
//
// cx-core-code#288: each side was the least of three runs in a row, the
// membership filter's three first. Under the landing gate's load a run read
// one spike while the rest read 1.23-1.46: 1.625 (run 0; ta 10,568,000 ns
// against tb 6,504,417), 1.705 (run 0), 1.704 (run 3), 1.649 (run 9) — and
// once 1.008, the spike on the other side. A thread clock (now-cpu-ns) counts
// no time off the core, but a stretch on a slow core, or with the caches
// another job's, slows every instruction in it, and three runs in a row sit
// in one stretch. The two filters now alternate, A B B A A B B A A B, each
// side the least of its five: a stretch long enough to hold every run of one
// side holds runs of the other, and the order puts neither side first.
//
// cx-private#2102: on box-2 arm64 (VJOBS 12 full suite, then alone) one run in
// ten still read over: 1.609 (ta 9,918,125 ns against tb 6,165,750) while the
// other nine read 1.37-1.48. Forty runs with all ten reads kept (STREAMS
// state/measure/sound-2102/m1-j14.out) show the shape: in a steady run each
// side's least read is matched by two more of its reads within 1.05x, and the
// ratio reads 1.35-1.44; in a stretch of contention one side may never read
// an uncontended moment, so its least sits 10-33 % under its next read, and
// the run read anything from 0.924 to 1.819. At load1 25-32 (m2-j14.out:
// 28 cores, 14 busy loops beside it) no run read steady and two agreeing reads
// still judged 1.830 once: one matching read can be a coincidence there. A
// side's least read is its cost only when two more of its five corroborate it
// (within 5 %). A run with an uncorroborated side is no reading
// of the row and is read again (at most scm_reads_max runs); every
// corroborated run is judged against the bound, and fewer than scm_runs
// corroborated runs fails the test with the reads — a box too contended to read
// the row is said, never passed, and never read as the bound broken.
//
// cx-core-code#470: under a loaded merge gate (load1 about 20, box-2) only 1
// of 30 runs read a corroborated least on both sides; alone at load1 22-23 it
// read the same three times, and at 5-8 it passed. A clock read on a box that
// busy says nothing, however it is retried. The row is now read in processor
// instructions — the count perf:count reads (process rusage on macOS,
// perf_event user-space instructions on Linux) — which a busy box does not
// move: each filter runs in a cx process of its own, and its cost is that
// process's instructions less those of the same program with no filter (the
// start-up). Each program runs three times; its least count and its next
// one bound its count. A busy box adds instructions (a count never reads
// low): at load1 35-100 a program's next count sat up to 5 M over its least
// (the start-up's 52 M moved 5-6 %, a filter program's 270 M up to 2 %).
// A spread of that size cannot turn the row, so each cost is read as a range
// (least less the start-up's next, to next less the start-up's least), and
// the row is judged only where every value in the ranges gives one answer: it
// holds if the costliest membership is within 1.25x the cheapest [=], and is
// over if the cheapest membership is over 1.25x the costliest [=]. Ranges that
// straddle the bound are read again (scm_tries), then said, never judged. A
// fixed 2 % steadiness gate read 'moved' in 8 of 31 rounds at load1 35-100
// (STREAMS state/measure/s470/run1, run2). No busy loops are added: a count
// needs none, and the gate is busy enough.
//
// The bound is 1.25x in instructions (keeper core-seat-12131515v, 12-17). The
// clock's 1.5x read a steady 1.35-1.44 (a 4-11 % margin); in instructions the
// same filters read 1.134-1.180 at load1 20-100 (prod cx e9f864759, box-2), so
// 1.5x there would be the looser bar, and 1.25x keeps a margin of the same
// size. A CONTROL holds the count to its purpose: a filter with two
// membership calls an item (about 2.0x) must read over the bound, or the row
// is not read at all. Where the system gives no count (a kernel that refuses
// perf_event, no `perf`, Windows) the test prints SKIP and checks nothing.
//
// Judged as the row is judged (FIX1969 (a)): in an optimized cx — `cx version`
// reads `build    optimized` — and read only otherwise. The binary is the
// prod cx (target/cx; SET_CONTAINS_COST_CX names another), never cx-dev,
// whose ratio says nothing about the shipped call.

const scm_reads = 3
const scm_tries = 3

const scm_head = "[?lib 'cx-stdlib/set' as=set] [?let [= \$s [\$set:of (1, 2, 3)]] [\$count [?for [in \$n [\$range 1 200000]]"

// the start-up: the same program, its loop two items with no filter
const scm_prog0 = "[?lib 'cx-stdlib/set' as=set] [?let [= \$s [\$set:of (1, 2, 3)]] [\$count [?for [in \$n [\$range 1 2]] [yield \$n]]]]"
// a: the row's membership filter; b: the row's [=] filter
const scm_proga = scm_head + ' [where [not [\$set:contains \$s \$n]]] [yield \$n]]]]'
const scm_progb = scm_head + ' [where [not [= \$n 7]]] [yield \$n]]]]'
// the control: two membership calls an item — must read over the bound
const scm_progc = scm_head +
	' [where [not [\$set:contains \$s \$n]]] [where [not [\$set:contains \$s [+ \$n 7]]]] [yield \$n]]]]'

fn scm_cx() string {
	env := os.getenv('SET_CONTAINS_COST_CX')
	p := if env != '' { env } else { os.join_path(@VMODROOT, 'target', 'cx') }
	if !os.is_file(p) {
		testenv.skip_lane('missing prerequisite: the prod cx (vcx/target/cx) is not built — run `make build-vcx` (cx-core-code#276 reads the shipped call)')
	}
	return p
}

fn scm_optimized(cx string) bool {
	r := os.execute('${os.quoted_path(cx)} version')
	return r.exit_code == 0 && r.output.contains('build    optimized')
}

// scm_counter: the command that wraps a run and reports its instructions,
// '' where the system gives none.
fn scm_counter() string {
	$if macos {
		if os.is_file('/usr/bin/time') {
			return '/usr/bin/time -l'
		}
		return ''
	} $else $if linux {
		if os.find_abs_path_of_executable('perf') or { '' } != '' {
			r := os.execute('perf stat -x, -e instructions:u -- true')
			if r.exit_code == 0 && scm_parse_instr(r.output) > 0 {
				return 'perf stat -x, -e instructions:u --'
			}
		}
		return ''
	} $else {
		return ''
	}
}

// scm_parse_instr: the instruction count in a counter's report, -1 if none.
// macOS: `   297199995  instructions retired`; Linux perf -x,: `297199995,,instructions:u,…`.
fn scm_parse_instr(out string) i64 {
	for line in out.split_into_lines() {
		t := line.trim_space()
		if t.ends_with('instructions retired') {
			return t.all_before(' ').i64()
		}
		if t.contains(',instructions') {
			v := t.all_before(',')
			if v != '' && v.bytes().all(it.is_digit()) {
				return v.i64()
			}
		}
	}
	return -1
}

// scm_count: the least instruction count of scm_reads runs of PROG, the
// second least, and the program's answers (each must be WANT).
fn scm_count(counter string, cx string, prog string, want string) (i64, i64) {
	mut xs := []i64{}
	for i in 0 .. scm_reads {
		r :=
			os.execute('${counter} env CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)} 2>&1')
		assert r.exit_code == 0, 'run ${i}: rc ${r.exit_code} ${r.output}'
		assert r.output.trim_space().starts_with(want), 'run ${i}: the program answered ${r.output.all_before('\n')}, not ${want}'
		n := scm_parse_instr(r.output)
		assert n > 0, 'run ${i}: no instruction count in ${r.output}'
		xs << n
	}
	xs.sort()
	return xs[0], xs[1]
}

// ScmRange: a cost as the range its counts allow.
struct ScmRange {
	lo i64
	hi i64
}

fn scm_range(least i64, next i64, least0 i64, next0 i64) ScmRange {
	return ScmRange{
		lo: least - next0
		hi: next - least0
	}
}

// scm_verdict: 'holds' if every A in its range is within 1.25x every B,
// 'over' if every A is over 1.25x every B, '' if the ranges straddle the bound.
fn scm_verdict(a ScmRange, b ScmRange) string {
	if b.lo <= 0 {
		return ''
	}
	if 4 * a.hi <= 5 * b.lo {
		return 'holds'
	}
	if 4 * a.lo > 5 * b.hi {
		return 'over'
	}
	return ''
}

fn test_set_contains_filter_holds_its_bound_in_instructions() {
	cx := scm_cx()
	counter := scm_counter()
	if counter == '' {
		println('SKIP set_contains_cost_margin: this system gives no instruction count (cx-core-code#470)')
		return
	}
	judged := scm_optimized(cx)
	mut lines := []string{}
	for t in 0 .. scm_tries {
		i0, n0 := scm_count(counter, cx, scm_prog0, '2')
		ia, na := scm_count(counter, cx, scm_proga, '199997')
		ib, nb := scm_count(counter, cx, scm_progb, '199999')
		ic, nc := scm_count(counter, cx, scm_progc, '199997')
		ra := scm_range(ia, na, i0, n0)
		rb := scm_range(ib, nb, i0, n0)
		rc := scm_range(ic, nc, i0, n0)
		row := scm_verdict(ra, rb)
		ctl := scm_verdict(rc, rb)
		line := 'try ${t}: start-up ${i0}..${n0}, membership ${ra.lo}..${ra.hi} (${f64(ia - i0) / f64(ib - i0):.3f}x), [=] ${rb.lo}..${rb.hi}, control ${rc.lo}..${rc.hi} (${f64(ic - i0) / f64(ib - i0):.3f}x) instructions: row ${row}, control ${ctl}'
		println('set_contains_cost_margin: ${line} (judged: ${judged})')
		lines << line
		if !judged {
			return
		}
		if row == '' || ctl == '' {
			continue
		}
		assert ctl == 'over', 'the control (two membership calls an item) met the 1.25x bound: ${line} — the count no longer reads the row (cx-core-code#470)'
		assert row == 'holds', 'set:contains filter over 1.25x the [=] filter in instructions (cx-core-code#276, #470): ${line}'
		return
	}
	assert false, 'no try of ${scm_tries} read the row: its counts straddle the 1.25x bound (cx-core-code#470): ${lines}'
}

fn test_scm_parse_instr_reads_both_reports() {
	assert scm_parse_instr('199997\n        0.03 real         0.02 user\n           297199995  instructions retired\n            85301424  cycles elapsed\n') == 297199995
	assert scm_parse_instr('199999\n265569146,,instructions:u,1203711,100.00,,\n') == 265569146
	assert scm_parse_instr('199999\n<not supported>,,instructions:u,0,0.00,,\n') == -1
	// run2 round 7 at load1 91 (the 2 % gate read 'moved'): the row holds and the control is over.
	rb := scm_range(267660736, 273006485, 50579648, 53087166)
	assert scm_verdict(scm_range(298091420, 300305520, 50579648, 53087166), rb) == 'holds'
	assert scm_verdict(scm_range(484182126, 486279325, 50579648, 53087166), rb) == 'over'
	// ranges across the bound are no reading
	assert scm_verdict(ScmRange{ lo: 250, hi: 270 }, ScmRange{
		lo: 200
		hi: 210
	}) == ''
	assert scm_verdict(ScmRange{ lo: 240, hi: 250 }, ScmRange{
		lo: 200
		hi: 210
	}) == 'holds'
	assert scm_verdict(ScmRange{ lo: 270, hi: 280 }, ScmRange{
		lo: 200
		hi: 210
	}) == 'over'
}
