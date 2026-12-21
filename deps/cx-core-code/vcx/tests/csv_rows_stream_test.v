module main

import os
import strings
import testenv

// csv_rows_stream_test.v — cx-core-code#131: csv:rows streams "a file of any
// size" (csv.md §3.1), but as an [$unfold] of row pairs it was watched by the
// generator force budget and refused past 1,000,000 records (CXER0100
// 'generator exceeded force budget': cx-examples csv-aggregate's 2,000,000-row
// file). It is now a host pull source, bounded by the file it reads, as
// io:line-iter is. And a [group-by] partitioned as its frames flow
// (cx-private#1869) reads such a source one row at a time instead of forcing it
// whole: the collector's largest live set (VGC_GCTRACE `marked=`, not a time,
// so the bound does not move with load) stays near the groups' columns.
// Measured on box-2 2026-10-10: the fold of 1,000,005 rows answers on the fix
// (it refused before); the grouped walk over 200,000 rows marked 155 MB
// forced, 23 MB pulled.

const stream_rows = 1_000_005

const grouped_rows = 200_000

const grouped_budget_mb = 64

fn write_csv(name string, rows int) string {
	path := os.join_path(os.temp_dir(), '${name}_${os.getpid()}.csv')
	mut sb := strings.new_builder(rows * 12)
	sb.write_string('k,v\n')
	for i in 1 .. rows + 1 {
		sb.write_string('${i % 4},${i % 10}\n')
	}
	os.write_file(path, sb.str()) or { panic(err) }
	return path
}

fn max_marked(out string) int {
	mut m := 0
	for line in out.split_into_lines() {
		if !line.starts_with('[gc ') {
			continue
		}
		for f in line.split(' ') {
			if f.starts_with('marked=') {
				v := f.all_after('marked=').all_before('MB').int()
				if v > m {
					m = v
				}
			}
		}
	}
	return m
}

fn run_cx(prog string, extra_env string) string {
	cx := testenv.cx_bin()
	res := os.execute('${extra_env} ${os.quoted_path(cx)} --allow-read -e ${os.quoted_path(prog)} 2>&1')
	assert res.exit_code == 0, 'cx -e failed: ${res.output.limit(2000)}'
	return res.output
}

fn answer_of(out string) string {
	return out.split_into_lines().filter(!it.starts_with('[gc ') && !it.starts_with('[gate ')).join('').trim_space()
}

fn test_csv_rows_folds_past_the_generator_budget() {
	path := write_csv('csv_rows_1m', stream_rows)
	defer {
		os.rm(path) or {}
	}
	prog := "[?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/io' as=io] " +
		"[?reduce [\$csv:rows [\$io:open '${path}' \"r\"]] [using [?fn (\$a \$r) [+ \$a 1]]] [init 0]]"
	got := answer_of(run_cx(prog, ''))
	assert got == '${stream_rows}', 'csv:rows over ${stream_rows} records answered ${got.limit(300)} (want ${stream_rows}; CXER0100 = the force budget watched a handle reader again)'
}

fn test_a_group_by_over_csv_rows_pulls_one_row_at_a_time() {
	path := write_csv('csv_rows_grouped', grouped_rows)
	defer {
		os.rm(path) or {}
	}
	prog := "[?lib 'cx-stdlib/csv' as=csv] [?lib 'cx-stdlib/io' as=io] " +
		"[\$count [?for [in \$r [\$csv:rows [\$io:open '${path}' \"r\"]]] [group-by \$r.k] [yield \$count]]]"
	out := run_cx(prog, 'VGC_GCTRACE=1')
	assert answer_of(out) == '4', 'wrong group count: ${answer_of(out).limit(300)}'
	marked := max_marked(out)
	assert marked < grouped_budget_mb, 'a [group-by] over ${grouped_rows} csv:rows rows marked ${marked} MB live (budget ${grouped_budget_mb} MB): the source was forced whole'
}
