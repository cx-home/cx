module main

import os
import testenv

// xlsx_stream_test.v — cx-core-code#157: xlsx:rows reads one sheet of an .xlsx
// off an io handle a row at a time (xlsx.md §3.3): the shared strings and the
// stylesheet are read whole, the worksheet part is inflated and scanned
// through a fixed window as rows are pulled, so "the sheet never sits in
// memory, inflated or not". The bound is the collector's largest live set
// (VGC_GCTRACE `marked=`, not a time, so it does not move with load), as
// csv_rows_stream_test.v bounds csv:rows.
//
// The workbook is emitted by cx itself: 300,000 rows of an int, a text cell
// with seven distinct strings (the shared-strings table is bounded by the
// distinct strings, §3.3) and a float — a 35 MB worksheet part, 6.7 MB zipped.
// Measured on box-2 2026-10-20 (cx-dev): the [?reduce] over rows marked 2 MB
// live (peak RSS 18 MB); parse of the same file marked 143 MB (RSS 184 MB).

const stream_rows = 300_000

const stream_budget_mb = 16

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

fn run_cx(flags string, prog string, extra_env string) string {
	cx := testenv.cx_bin()
	res := os.execute('${extra_env} ${os.quoted_path(cx)} ${flags} -e ${os.quoted_path(prog)} 2>&1')
	assert res.exit_code == 0, 'cx -e failed: ${res.output.limit(2000)}'
	return res.output
}

fn answer_of(out string) string {
	return out.split_into_lines().filter(!it.starts_with('[gc ') && !it.starts_with('[gate ')).join('').trim_space()
}

// write_book emits the workbook with cx and answers its path.
fn write_book(name string) string {
	path := os.join_path(os.temp_dir(), '${name}_${os.getpid()}.xlsx')
	prog := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
		"[\$io:write-file-bytes '${path}' [\$xlsx:emit {sheets: ({name: 'Big', rows: " + "[?for [in \$i [\$range 1 ${stream_rows}]] [yield [\$i, [\$concat 'name-' [% \$i 7]], [* \$i 0.5]]]]})}]]"
	run_cx('--allow-read --allow-write', prog, '')
	assert os.exists(path), 'the workbook was not written: ${path}'
	return path
}

fn test_rows_folds_a_large_sheet_holding_one_row() {
	path := write_book('xlsx_rows_stream')
	defer {
		os.rm(path) or {}
	}
	// (a) and (b): the fold counts every row; the live set stays far below the
	// inflated sheet (35 MB) and the rows as nodes (parse: 143 MB)
	prog := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
		"[?reduce [\$xlsx:rows [\$io:open '${path}' \"r\"] 1] [using [?fn (\$a \$r) [+ \$a [\$nth \$r 1]]]] [init 0]]"
	out := run_cx('--allow-read', prog, 'VGC_GCTRACE=1')
	want := i64(stream_rows) * i64(stream_rows + 1) / 2
	assert answer_of(out) == '${want}', 'rows over ${stream_rows} rows folded ${answer_of(out).limit(300)} (want the sum ${want})'
	marked := max_marked(out)
	assert marked < stream_budget_mb, 'a [?reduce] over ${stream_rows} xlsx:rows rows marked ${marked} MB live (budget ${stream_budget_mb} MB): the sheet was held'
	// $count's host-pull fast path, by sheet name
	cnt := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] [\$count [\$xlsx:rows [\$io:open '${path}' \"r\"] 'Big']]"
	assert answer_of(run_cx('--allow-read', cnt, '')) == '${stream_rows}'
	// (c) an early stop leaves the handle open, and closable
	stop := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
		"[?let [= \$h [\$io:open '${path}' \"r\"]] [= \$t [?for [in \$r [\$xlsx:rows \$h 1]] [take 3] [yield [\$nth \$r 2]]]] (\$t, [\$io:close \$h])]"
	assert answer_of(run_cx('--allow-read', stop, '')) == '((name-1, name-2, name-3), null)'
}

fn test_rows_refuses_what_is_not_a_seekable_file() {
	// a standard stream (§3.3: the central directory is read from the end)
	prog := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/env'] " +
		"[?let [= \$r [\$xlsx:rows [\$env:stdin] 1]] [?if [\$is-err \$r] [then \$r@code] [else 'an iterator']]]"
	assert answer_of(run_cx('--allow-read', prog, '')) == "'cx-err:CXER7505'"
	$if !windows {
		// a FIFO opened by path is not a regular file
		fifo := os.join_path(os.temp_dir(), 'xlsx_rows_fifo_${os.getpid()}')
		os.execute('mkfifo ${os.quoted_path(fifo)}')
		defer {
			os.rm(fifo) or {}
		}
		if os.exists(fifo) {
			// O_RDWR so the open does not wait for a writer
			p := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
				"[?let [= \$r [\$xlsx:rows [\$io:open '${fifo}' \"r+\"] 1]] [?if [\$is-err \$r] [then \$r@code] [else 'an iterator']]]"
			assert answer_of(run_cx('--allow-read --allow-write', p, '')) == "'cx-err:CXER7505'"
		}
	}
}

// The streaming writer (§3.4): 300,000 rows written a row at a time — an int,
// a text cell (inline, so no shared-strings table grows), a float and a date —
// hold the style table and the entry's deflater, never the sheet. Measured on
// box-2 2026-10-20 (cx-dev): marked 2 MB live, peak RSS 19 MB; openpyxl
// (read_only) read back all 300,000 rows with their values and the date.
const write_budget_mb = 16

fn test_writer_writes_a_large_sheet_holding_one_row() {
	path := os.join_path(os.temp_dir(), 'xlsx_writer_stream_${os.getpid()}.xlsx')
	defer {
		os.rm(path) or {}
	}
	prog := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
		"[?let [= \$h [\$io:open '${path}' \"w\"]] [= \$w [\$xlsx:writer \$h]] [= \$a [\$xlsx:write-sheet \$w 'Big']] " +
		"[= \$n [?reduce [\$range 1 ${stream_rows}] [using [?fn (\$acc \$i) [?let [= \$x [\$xlsx:write-row \$w [\$i, [\$concat 'name-' \$i], [* \$i 0.5], 2026-10-20]]] [+ \$acc 1]]]] [init 0]]] " +
		'[= \$f [\$xlsx:finish \$w]] [= \$c [\$io:close \$h]] \$n]'
	out := run_cx('--allow-read --allow-write', prog, 'VGC_GCTRACE=1')
	assert answer_of(out) == '${stream_rows}', 'the writer answered ${answer_of(out).limit(300)}'
	marked := max_marked(out)
	assert marked < write_budget_mb, 'writing ${stream_rows} rows through xlsx:write-row marked ${marked} MB live (budget ${write_budget_mb} MB): the sheet was held'
	// read back a row at a time: every row, the last one whole
	back := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
		"[?reduce [\$xlsx:rows [\$io:open '${path}' \"r\"] 'Big'] [using [?fn (\$a \$r) [+ \$a [\$nth \$r 1]]]] [init 0]]"
	want := i64(stream_rows) * i64(stream_rows + 1) / 2
	assert answer_of(run_cx('--allow-read', back, '')) == '${want}'
	last := "[?lib 'cx-stdlib/xlsx'] [?lib 'cx-stdlib/io'] " +
		"[?reduce [\$xlsx:rows [\$io:open '${path}' \"r\"] 1] [using [?fn (\$a \$r) \$r]] [init null]]"
	assert answer_of(run_cx('--allow-read', last, '')) == "[${stream_rows}, 'name-${stream_rows}', 1.5e5, 2026-10-20]"
}
