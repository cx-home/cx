module main

import os
import testenv

// native_for_round_regrow_elem_test.v — cx-core-code#324: a `cx build
// --native` program is never slower than the same program under the walker.
// The store's bulk-write bench (w26.cx gen mode) builds its rows 10,000 a
// slice: one comprehension yields an element built from string interpolation
// per row (doc-of, an element literal the OUT evaluates through a host call),
// a second yields one interpolated string per row (the aliases). Built on core
// 86fc82907 it read 1.38x the walker's time at 1 M rows and 1.41x at 10 M on
// box-p, 1.50x on box-2: its main thread spent ~40 % of its samples in memmove
// inside the round-release (for_round_release copied each slice's collection
// to the stack and back at EVERY round once the collection passed half an
// arena chunk — O(n^2) in a slice's 10,000 rounds; for the strings
// comprehension each string's bytes too) and 13 % in munmap. b219e90d0
// (cx-private#2052) gives the copy back room to grow and measures from it;
// native_for_round_regrow_test reads that for a comprehension of ints. This
// reads it for w26's two shapes: the OUT answers as the walker does, and its
// time (best of three, interleaved with the walker's) is within the walker's
// plus 20 % (the bound leaves room for load — 86fc82907 read 5.6x on box-2; the graded read of #324 is the
// box-p table at native <= walker).

fn nre_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const nre_prog = '[?lib \'cx-stdlib/env\' as=env]
[?lib \'cx-stdlib/strings\' as=str]
[?lib \'cx-stdlib/time\' as=t]
[?lib \'cx-stdlib/math\' as=math]
[?const per 10000]
[?const statuses (\'new\', \'paid\', \'shipped\', \'closed\')]
[?def doc-of (\$i)
  [row id=[\$string \$i] [customer [?str "customer-{[% \$i 100000]}"]] [total [?str "{[% [* \$i 7] 100000]}.{[% \$i 100]}"]]
       [status [\$nth \$statuses [+ [% \$i 4] 1]]] [updated_at [?str "2026-10-{[+ [% \$i 28] 1]}T12:{[% \$i 60]}:00Z"]]]]
[?def slice-of (\$from \$to) [?to-sequence [?for [in \$i [\$range \$from \$to]] [yield [\$doc-of \$i]]]]]
[?let [= \$n [\$str:to-int [\$nth [\$env:argv] 2]]]
      [= \$t0 [\$t:monotonic-now]]
      [= \$k [?loop [= \$from 1] [= \$acc 0] [= \$last \'\']
              [?if [> \$from \$n] [then [break [?str "{\$acc} {\$last}"]]]
                [else [?let [= \$to [\$min \$n [+ \$from [- \$per 1]]]]
                            [= \$ds [\$slice-of \$from \$to]]
                            [= \$as [?to-sequence [?for [in \$d \$ds] [yield [?str "orders/{\$d@id}"]]]]]
                        [continue [+ \$to 1] [+ \$acc [+ [\$count \$ds] [\$count \$as]]] [\$nth \$as [\$count \$as]]]]]]]]
      [= \$ms [\$math:round [/ [- [\$t:monotonic-now] \$t0] 1000000.0e0]]]
  [?do [\$env:write-line [?str "{\$k} ms={\$ms}"]] [\$env:exit 0]]]
'

// nre_run runs CMD and answers its printed line's answer part and its ms
fn nre_run(cmd string, what string) (string, i64) {
	r := os.execute("perl -e 'alarm 300; exec @ARGV' ${cmd}")
	assert r.exit_code == 0, '${what}: rc ${r.exit_code}: ${r.output}'
	line := r.output.trim_space().all_after_last('\n')
	assert line.contains(' ms='), '${what}: ${r.output}'
	return line.all_before(' ms='), line.all_after(' ms=').i64()
}

fn test_rows_built_from_interpolation_ten_thousand_a_slice_are_no_slower_native() {
	if !nre_kit() {
		return
	}
	// the optimised cx beside cx-dev when it is built: testenv.cx_bin() answers cx-dev
	// first, and an unoptimised walker is slow enough to hide the 5x this reads (core
	// 2afc4b87c, box-p: native 2,177-2,285 ms against the optimised walker's 423-438 at
	// 200,000 rows, under cx-dev's walker within the + 20 %)
	dev := testenv.cx_bin()
	prod := os.join_path(os.dir(dev), 'cx')
	cx := if os.is_file(prod) { prod } else { dev }
	dir := os.join_path(os.temp_dir(), 'nre_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, nre_prog) or { panic(err) }
	out := os.join_path(dir, 'n')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	b :=
		os.execute("cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- 20000")
	assert b.exit_code == 0, 'build --native: ${b.output}'
	n := 200000
	// every row and every alias held (2 x n), and the last slice's last alias
	mut want := ''
	mut best_w := i64(-1)
	mut best_n := i64(-1)
	for round in 0 .. 3 {
		wa, wms := nre_run('env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${n}',
			'walker round ${round}')
		na, nms := nre_run('${os.quoted_path(out)} ${n}', 'native OUT round ${round}')
		assert na == wa, 'native answers ${na}, the walker ${wa}'
		want = wa
		if best_w < 0 || wms < best_w {
			best_w = wms
		}
		if best_n < 0 || nms < best_n {
			best_n = nms
		}
	}
	assert want == '${2 * n} orders/${n}', 'walker: ${want}'
	println('native_for_round_regrow_elem: ${n} rows, 10,000 a slice: native ${best_n} ms, walker ${best_w} ms (best of 3 each), native / walker ${f64(best_n) / f64(best_w):.3f}')
	assert best_n * 10 <= best_w * 12, 'native OUT ${best_n} ms against the walker ${best_w} ms (best of 3 each): the round-release copies the collection at every round (O(n^2) in a slice, cx-core-code#324)'
}
