module main

import os
import testenv

// string_eq_cost_margin_test.v — https://github.com/cx-home/cx-core-code/issues/449:
// one more string [=] test in a compiled run costs at most 400 instructions
// and at most 1.25x one more integer [=] test.
//
// On core 15755a5ce (design-core449a, box-2, three rounds) a string test cost
// 866 instructions and an integer test 287 (3.0x): two strings left
// exec_node's in-place arms for exec_op_rest, which asked the walker's
// nodes_equal -> scalar_nodes_equal, copying both operands into a ScalarValue
// and trying the float-bits, exact-number, duration and time arms before the
// string arm. The string arm of exec_node answers the pair in place.
//
// The read: the issue's programs — a [?def] whose [?for] arm runs K more
// `[= $m "zz<j>"]` tests (string) or `[= $n <j>]` tests (integer) before the
// same last test, every one false — at 2,000 and 102,000 items. A test's cost
// is ((K=4 at 102,000 - K=4 at 2,000) - (K=0 at 102,000 - K=0 at 2,000)) /
// 100,000 / 4: the start-up, the loop and the last test cancel. Each count is
// the least of sec_reads runs of instructions retired (macOS rusage; Linux
// perf_event user-space instructions), which a busy box does not raise past
// its noise: 100,000 items x 4 tests divide a run's noise by 400,000. Where the
// system gives no count (Linux with no perf_event, Windows) the test prints
// SKIP and checks nothing. Judged in an optimized cx (`build    optimized`),
// the prod cx (target/cx; STRING_EQ_COST_CX names another), as
// set_contains_cost_margin_test.v is; read only otherwise.

const sec_reads = 3

const sec_short = 2000
const sec_long = 102000

// sec_prog: the issue's program, K more tests of kind `s` (string) or `i`
// (integer), the item's answer $i when every test is false.
fn sec_prog(kind string, k int) string {
	mut tests := []string{}
	for j := k - 1; j >= 0; j-- {
		tests << if kind == 's' { '[= \$m "zz${j}"]' } else { '[= \$n ${j}]' }
	}
	mut arm := '[?if [= \$m "get"] [then 0] [else \$i]]'
	for t in tests.reverse() {
		arm = '[?if ${t} [then 0] [else ${arm}]]'
	}
	return '[?lib \'cx-stdlib/env\' as=env]
[?def g scope=private impure [returns any] (\$n::int \$m::string)
  [\$count [?to-sequence [?for [in \$i [\$range 1 \$n]] [yield ${arm}]]]]]
[?let [= \$n [\$str-to-int [\$nth [\$env:argv] 2]]] [= \$m [\$nth [\$env:argv] 3]]
  [\$env:write-line [\$string [\$g \$n \$m]]]]
'
}

fn sec_cx() string {
	env := os.getenv('STRING_EQ_COST_CX')
	p := if env != '' { env } else { os.join_path(@VMODROOT, 'target', 'cx') }
	if !os.is_file(p) {
		testenv.skip_lane('missing prerequisite: the prod cx (vcx/target/cx) is not built — run `make build-vcx` (cx-core-code#449 reads the shipped run)')
	}
	return p
}

fn sec_optimized(cx string) bool {
	r := os.execute('${os.quoted_path(cx)} version')
	return r.exit_code == 0 && r.output.contains('build    optimized')
}

// sec_counter: the command that wraps a run and reports its instructions,
// '' where the system gives none.
fn sec_counter() string {
	$if macos {
		if os.is_file('/usr/bin/time') {
			return '/usr/bin/time -l'
		}
		return ''
	} $else $if linux {
		if os.find_abs_path_of_executable('perf') or { '' } != '' {
			r := os.execute('perf stat -x, -e instructions:u -- true')
			if r.exit_code == 0 && sec_parse_instr(r.output) > 0 {
				return 'perf stat -x, -e instructions:u --'
			}
		}
		return ''
	} $else {
		return ''
	}
}

// sec_parse_instr: the instruction count in a counter's report, -1 if none.
fn sec_parse_instr(out string) i64 {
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

// sec_count: the least instruction count of sec_reads runs of the program
// file PROG over N items; each run must answer N.
fn sec_count(counter string, cx string, prog string, n int) i64 {
	mut least := i64(-1)
	for i in 0 .. sec_reads {
		r :=
			os.execute('${counter} env CX_NATIVE=0 CX_GC_START_MB=1024 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${n} x 2>&1')
		assert r.exit_code == 0, 'run ${i} of ${prog}: rc ${r.exit_code} ${r.output}'
		assert r.output.trim_space().starts_with('${n}'), 'run ${i} of ${prog}: the program answered ${r.output.all_before('\n')}, not ${n}'
		c := sec_parse_instr(r.output)
		assert c > 0, 'run ${i} of ${prog}: no instruction count in ${r.output}'
		if least < 0 || c < least {
			least = c
		}
	}
	return least
}

// sec_test_cost: one more test's instructions for kind `s` or `i`.
fn sec_test_cost(counter string, cx string, dir string, kind string) f64 {
	mut slope := []i64{}
	for k in [0, 4] {
		p := os.join_path(dir, 'cmp_${kind}${k}.cx')
		os.write_file(p, sec_prog(kind, k)) or { panic(err) }
		slope << sec_count(counter, cx, p, sec_long) - sec_count(counter, cx, p, sec_short)
	}
	return f64(slope[1] - slope[0]) / f64(sec_long - sec_short) / 4.0
}

fn test_a_string_eq_test_costs_at_most_400_instructions_and_1_25x_an_int_test() {
	cx := sec_cx()
	counter := sec_counter()
	if counter == '' {
		println('SKIP string_eq_cost_margin: this system gives no instruction count (cx-core-code#449)')
		return
	}
	judged := sec_optimized(cx)
	dir := os.join_path(os.temp_dir(), 'cx_string_eq_cost_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	s := sec_test_cost(counter, cx, dir, 's')
	i := sec_test_cost(counter, cx, dir, 'i')
	line := 'a string [=] test ${s:.1f} instructions, an integer [=] test ${i:.1f} (${s / i:.3f}x)'
	println('string_eq_cost_margin: ${line} (judged: ${judged})')
	if !judged {
		return
	}
	// the control: the count reads the loop (an integer test is not free)
	assert i >= 100, 'an integer [=] test read ${i:.1f} instructions — the count no longer reads the loop (cx-core-code#449): ${line}'
	assert s <= 400, 'a string [=] test over 400 instructions (cx-core-code#449): ${line}'
	assert 4 * s <= 5 * i, 'a string [=] test over 1.25x an integer [=] test (cx-core-code#449): ${line}'
}

fn test_sec_prog_runs_k_tests_before_the_last() {
	p := sec_prog('s', 2)
	assert p.contains('[?if [= \$m "zz1"] [then 0] [else [?if [= \$m "zz0"] [then 0] [else [?if [= \$m "get"] [then 0] [else \$i]]]]]]')
	q := sec_prog('i', 1)
	assert q.contains('[yield [?if [= \$n 0] [then 0] [else [?if [= \$m "get"] [then 0] [else \$i]]]]]')
	assert sec_prog('s', 0).contains('[yield [?if [= \$m "get"] [then 0] [else \$i]]]')
}

fn test_sec_parse_instr_reads_both_reports() {
	assert sec_parse_instr('199997\n        0.03 real         0.02 user\n           297199995  instructions retired\n') == 297199995
	assert sec_parse_instr('199999\n265569146,,instructions:u,1203711,100.00,,\n') == 265569146
	assert sec_parse_instr('199999\n<not supported>,,instructions:u,0,0.00,,\n') == -1
}
