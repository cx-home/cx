module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// single_reader_memory_test.v — cx-private#1866 (a), #1863: a combinator chain
// written in place is read by exactly one consumer, so each stage drops the
// prefix its reader has passed and a bounded integer [$range] source is read
// in place (code.md §6.7). Measured on cx-core-code d7721ead at N = 4,000,000
// (max resident set): `[$count [?filter [$range 1 N] …]]` 424 MB, a
// [?reduce] over a [?scan] 509 MB, a [?for] over a [?map] keeping one item 632 MB — O(n)
// per stage, GAPS-2's memo with no second reader to replay it for. Each
// program runs as a child and the kernel's record of the largest resident set
// any waited-for child reached (getrusage RUSAGE_CHILDREN) is its peak, as in
// idle_memory_test.v; one budget bounds all three, so the peak is the largest
// (66, 67 and 99 MB on the fix at N = 4,000,000 — a collector's steady state,
// flat from 1,000,000 to 8,000,000 — against 424, 509 and 632 MB before).

const chain_n = 4_000_000

const chain_budget_bytes = i64(160_000_000)

fn run_cx(cx string, prog string) string {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e ${prog} failed: ${res.output}'
	return res.output.trim_space()
}

fn test_a_chain_read_once_holds_constant_memory() {
	cx := testenv.cx_bin()
	assert run_cx(cx, '[\$count [?filter [\$range 1 ${chain_n}] [using [> _ 0]]]]') == '${chain_n}'
	assert run_cx(cx, '[?reduce [?scan [\$range 1 ${chain_n}] [using [?fn (\$s \$x) [+ \$s 1]]] [init 0]] [using [?fn (\$a \$x) \$x]] [init 0]]') == '${chain_n}'
	assert run_cx(cx, '[?for [in \$x [?map [\$range 1 ${chain_n}] [using [+ _ 1]]]] [where [= \$x ${chain_n}]] [yield \$x]]') == '${chain_n}'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < chain_budget_bytes, 'a chain read once peaked at ${peak} B resident (budget ${chain_budget_bytes} B; cx ${cx})'
}

// cx-core-code#231: [?chunks K …] written in place yields chunks of K source
// items, so its memo's dead prefix is counted in source items, not chunks:
// iter_trim_min (4,096) chunks of 10,000 held a host source whole — a
// 1,000,000-row $csv:rows 438 MB and a 2,000,000-line $io:line-iter 200 MB peak
// on cx-private bee434300, against 27 and 17 MB with the fix. The chain holds
// O(1) chunks per stage (code.md §8), under the same budget, for [?reduce] and
// for [?for] over [?chunks].
fn run_cx_read(cx string, prog string) string {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx --allow-read -e ${prog} failed: ${res.output}'
	return res.output.trim_space()
}

fn test_chunks_read_once_holds_constant_memory() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-chunks-231-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut csv := []string{cap: 1_000_001}
	csv << 'id,customer,total'
	for k in 1 .. 1_000_001 {
		csv << 'o-${k},c-${k % 9973},${k % 100000}.00'
	}
	csv_path := os.join_path(dir, 'rows.csv')
	os.write_file(csv_path, csv.join('\n') + '\n') or { panic(err) }
	mut lines := []string{cap: 2_000_000}
	for k in 1 .. 2_000_001 {
		lines << 'line ${k}'
	}
	lines_path := os.join_path(dir, 'lines.txt')
	os.write_file(lines_path, lines.join('\n') + '\n') or { panic(err) }
	assert run_cx_read(cx, "[?lib 'cx-stdlib/io' as=io] [?lib 'cx-stdlib/csv' as=csv] [?let [= \$h [\$io:open \"${csv_path}\" \"r\"]] [?reduce [?chunks 10000 [\$csv:rows \$h]] [using [?fn (\$n \$c) [+ \$n [\$count \$c]]]] [init 0]]]") == '1000000'
	assert run_cx_read(cx, "[?lib 'cx-stdlib/io' as=io] [?let [= \$h [\$io:open \"${lines_path}\" \"r\"]] [\$count [?for [in \$c [?chunks 10000 [\$io:line-iter \$h]]] [where [= [\$count \$c] 10000]] [yield 1]]]]") == '200'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < chain_budget_bytes, 'a chunked chain read once peaked at ${peak} B resident (budget ${chain_budget_bytes} B; cx ${cx})'
}
