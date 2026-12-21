module code

import os

// fused_csv_range_test.v — cx-private#2040 / #1923, csv-aggregate on [par k] (cx interpreted): each
// worker reads its byte range of the file the way the per-core ledger's program reads it,
//
//   [?let [= $h [$io:open PATH "r"]] [= $sales [$csv:rows $h]] [= $at [$io:seek $h START :start]]
//     [?for [in $s $sales] [take-while [<= [$io:tell $h] END]] [= $qty [cast $s.qty :int]]
//           [= $amount [* $qty [cast $s.price :decimal]]] [group-by ($s.region, $s.method)] REST…]]
//
// — csv:rows of the file, the handle moved to the range's first line, and a take-while that stops
// at the first row ending past END. That comprehension walked every row: the take-while clause kept
// it out of the fused pass the same grouping takes over a whole file (box-p, 2,000,000 rows, k = 1:
// 2.93 s on [par 1] against 0.33 s for the whole-file grouping and 2.61 s for Python's Pool of 1).
// The fused pass now reads [START, END) when END is a line start (or the file's end), and answers
// the walker's bytes; an END inside a line, or any other take-while, stays the walker's.

fn fcr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,region,method,qty,price'
	mut x := u64(2040)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${['north', 'south', 'east', 'west'][r % 4]},${['card', 'cash', 'wire'][(r >> 3) % 3]},${r % 9 + 1},${r % 97 + 1}.${(r >> 7) % 100:02}'
	}
	return sb.join('\n') + '\n'
}

fn fcr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fcr_prog(p string, start i64, end i64) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$h [\$io:open '${p}' \"r\"]]\n      [= \$sales [\$csv:rows \$h]]\n      [= \$at [\$io:seek \$h ${start} :start]]\n" +
		"  [?to-array [?for [in \$s \$sales]\n        [take-while [<= [\$io:tell \$h] ${end}]]\n        [= \$qty [cast \$s.qty :int]]\n" +
		"        [= \$amount [* \$qty [cast \$s.price :decimal]]]\n        [group-by (\$s.region, \$s.method)]\n" +
		"        [yield ([\$nth \$key 1], [\$nth \$key 2], \$count, [\$sum \$group/qty], [\$sum \$group/amount])]]]]"
}

fn test_a_byte_range_of_a_csv_file_bounded_by_a_take_while_on_tell_runs_fused_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-csv-range-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'sales.csv')
	text := fcr_csv(3000)
	os.write_file(p, text) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// the line starts: the first data row's, then every line's after it
	mut starts := []i64{}
	for i, ch in text {
		if ch == `\n` {
			starts << i64(i + 1)
		}
	}
	first := starts[0]
	size := i64(text.len)
	a := starts[starts.len / 3]
	b := starts[2 * starts.len / 3]
	// ranges at line starts: the whole file, the first, middle and last thirds
	for r in [[first, size], [first, a], [a, b], [b, size]] {
		prog := fcr_prog(p, r[0], r[1])
		walk := fcr_eval(prog, true)
		fused := fcr_eval(prog, false)
		assert !walk.starts_with('ERR '), '${r}: ${walk}'
		assert walk == fused, '${r}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_plan_runs.len > 0 && g_plan_runs.last().fused, '${r}: the bounded range walked'
	}
	// a file whose last line has no line feed (the per-core ledger's sales.csv): END at the file's
	// end is a range end, so the last range and the whole file run fused
	p2 := os.join_path(dir, 'sales-nolf.csv')
	text2 := text.trim_right('\n')
	os.write_file(p2, text2) or { panic(err) }
	size2 := i64(text2.len)
	for r in [[first, size2], [b, size2]] {
		prog2 := fcr_prog(p2, r[0], r[1])
		walk2 := fcr_eval(prog2, true)
		fused2 := fcr_eval(prog2, false)
		assert !walk2.starts_with('ERR '), 'no final line feed ${r}: ${walk2}'
		assert walk2 == fused2, 'no final line feed ${r}: the fused answer ${fused2.limit(160)} differs from the walker\'s ${walk2.limit(160)}'
		assert g_plan_runs.len > 0 && g_plan_runs.last().fused, 'no final line feed ${r}: the range ending at the file\'s end walked'
	}
	// an END inside a line: the walker's answer, whichever way it runs
	prog := fcr_prog(p, first, a + 3)
	walk := fcr_eval(prog, true)
	fused := fcr_eval(prog, false)
	assert !walk.starts_with('ERR '), 'mid-line: ${walk}'
	assert walk == fused, 'mid-line end: the answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
}
