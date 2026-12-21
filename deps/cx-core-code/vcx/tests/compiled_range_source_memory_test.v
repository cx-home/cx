module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// compiled_range_source_memory_test.v — cx-core-code#232: a bounded [$range]
// written in place as a combinator's source is read in place, never
// materialized (code.md §8). The compiled [?take]/[?drop]/[?chunks] forced their
// source to a collection first, so these forms built all 4,000,000 items: peak
// 334, 334, 353 and 206 MB on cx-private bee434300 (CX_NATIVE=0), where
// [?reduce [$range 1 N] …] alone peaks at 11 MB. Each program runs as a child
// and the kernel's largest resident set of any waited-for child is the peak,
// under single_reader_memory_test.v's budget for a chain read once.

const range_n = 4_000_000

const range_budget_bytes = i64(160_000_000)

fn run_cx(cx string, prog string) string {
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e ${prog} failed: ${res.output}'
	return res.output.trim_space()
}

fn test_take_drop_chunks_over_an_in_place_range_hold_constant_memory() {
	cx := testenv.cx_bin()
	assert run_cx(cx, '[?reduce [?take ${range_n} [\$range 1 ${range_n}]] [using [?fn (\$n \$c) [+ \$n 1]]] [init 0]]') == '${range_n}'
	assert run_cx(cx, '[?reduce [?drop 1 [\$range 1 ${range_n}]] [using [?fn (\$n \$c) [+ \$n 1]]] [init 0]]') == '${range_n - 1}'
	assert run_cx(cx, '[?reduce [?chunks 10000 [\$range 1 ${range_n}]] [using [?fn (\$n \$c) [+ \$n [\$count \$c]]]] [init 0]]') == '${range_n}'
	assert run_cx(cx, '[\$count [?for [in \$c [?chunks 10000 [\$range 1 ${range_n}]]] [where [= [\$count \$c] 10000]] [yield 1]]]') == '${range_n / 10000}'
	assert run_cx(cx, '[\$count [?for [in \$x [?drop 1 [\$range 1 ${range_n}]]] [where [= \$x ${range_n}]] [yield 1]]]') == '1'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < range_budget_bytes, 'an in-place range under take/drop/chunks peaked at ${peak} B resident (budget ${range_budget_bytes} B; cx ${cx})'
}
