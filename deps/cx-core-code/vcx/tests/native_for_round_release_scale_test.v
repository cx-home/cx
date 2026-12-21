module main

import os
import time
import testenv

// native_for_round_release_scale_test.v — cx-core-code#273 / #270 (the cx pivots
// kernels' load, cx-private#1934 census item E): a comprehension that yields one
// record holding strings per round keeps its output collection across a
// round-release measure (for_round_release). Once that collection is larger
// than the stack copy (native_compact_words_max words) it is never released,
// and it only grows — so every later round re-walked the whole collection to
// size it again and found it too large again: O(n^2) in the rows. TPC-H q01's
// load built --native-only took 1.0 / 4.0 / 16.8 s at 30,000 / 60,175 /
// 120,350 rows (box-2, perf-pivots/topc-255 3e0980b1) where the walker takes
// 0.05 / 0.09 / 0.16 s, so SF1's 6 M rows never finished. Here: 120,000 rows,
// the OUT built --native-only (trained on 1,000), its answer equal to the
// walker's, in well under the quadratic's time (5 s bound; ~0.1 s linear).

fn nrr_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or {
		''
	} == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

const nrr_prog = '[?lib \'cx-stdlib/io\' as=io]
[?lib \'cx-stdlib/csv\' as=csv]
[?lib \'cx-stdlib/env\' as=env]
[?let [= \$x [\$csv:rows [\$io:open [\$nth [\$env:argv] 2] "r"]]]
      [= \$d [?for [in \$r \$x] [yield {id1: \$r.id1, tag: \$r.tag, id6: [cast \$r.id6 :int], v3: [cast \$r.v3 :float]}]]]
      [= \$n [\$count \$d]]
      [= \$s [\$sum [?to-array [?for [in \$l \$d] [yield \$l.v3]]]]]
      [= \$f [\$nth \$d \$n]]
  [?do [\$env:write-line [?str "{\$n} {\$s} {\$f.id1} {\$f.tag} {\$f.id6}"]]
       [\$env:exit 0]]]
'

fn nrr_csv(path string, rows int) {
	mut b := []string{cap: rows + 1}
	b << 'id1,tag,id6,v3'
	for i in 0 .. rows {
		b << 'id${i % 100:03d},t${i % 7},${i},${f64(i % 1000) * 0.5}'
	}
	os.write_file(path, b.join('\n') + '\n') or { panic(err) }
}

fn test_a_record_yielding_comprehension_over_csv_rows_is_linear_in_the_rows() {
	if !nrr_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'nrr_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'load.cx')
	os.write_file(prog, nrr_prog) or { panic(err) }
	small := os.join_path(dir, 'small.csv')
	big := os.join_path(dir, 'big.csv')
	nrr_csv(small, 1000)
	nrr_csv(big, 120000)
	out := os.join_path(dir, 'n')
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	b :=
		os.execute("cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} perl -e 'alarm 600; exec @ARGV' ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)} -- ${os.quoted_path(small)}")
	assert b.exit_code == 0, 'build --native-only: ${b.output}'
	w :=
		os.execute("perl -e 'alarm 600; exec @ARGV' env CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)} ${os.quoted_path(big)}")
	assert w.exit_code == 0, 'walker: ${w.output}'
	sw := time.new_stopwatch()
	n :=
		os.execute("perl -e 'alarm 120; exec @ARGV' env CX_NATIVE_STRICT=list ${os.quoted_path(out)} ${os.quoted_path(big)}")
	ms := sw.elapsed().milliseconds()
	assert n.exit_code == 0, 'native OUT rc ${n.exit_code} after ${ms} ms: ${n.output}'
	assert n.output.trim_space() == w.output.trim_space(), 'native ${n.output} vs walker ${w.output}'
	assert w.output.trim_space().starts_with('120000 ')
	assert ms < 5000, 'native OUT over 120,000 rows took ${ms} ms (quadratic round-release measure; linear is ~0.1 s)'
}
