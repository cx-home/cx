module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// for_collect_memory_test.v — cx-core-code#233: a [?for] in expression position
// is collected into its sequence (code.md §8.3), and 3,000,000 strings
// collected so peak at or under Python 3.12's peak for the same list
// (`[str(i) for i in range(1, 3000001)]`: 176 MiB). The compiled comprehension
// doubled its yield buffer through the walk and then copied the answer out of
// it, holding the items about three times at the peak: 247 MiB on cx-private
// de08ee624. A root comprehension whose only generator is an int range, with
// nothing after it but binds, now sizes its buffer to the range, and a large
// answer with no empty yield is the buffer itself.

// BUDGET_NOTE: Python 3.12's peak for the same list, 176 MiB (x3 identical)
const collect_budget_bytes = i64(176 * 1024 * 1024)

fn run_cx(prog string) string {
	res := os.execute('${os.quoted_path(testenv.cx_bin())} -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e ${prog} failed: ${res.output}'
	return res.output.trim_space()
}

fn test_three_million_collected_strings_peak_under_python() {
	assert run_cx('[\$count [?for [in \$i [\$range 1 3000000]] [yield [\$string \$i]]]]') == '3000000'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak <= collect_budget_bytes, '3,000,000 collected strings peaked at ${peak} B resident (Python 3.12: ${collect_budget_bytes} B)'
}

fn test_a_handed_out_answer_reads_as_the_copied_one() {
	// the answer's items, in order, past the hand-out length
	assert run_cx('[?let [= \$s [?for [in \$i [\$range 1 5000]] [yield [\$string \$i]]]] [\$concat [\$first \$s] "," [\$last \$s] "," [\$count \$s]]]') == "'1,5000,5000'"
	// an empty yield `()` is dropped (code.md §8.3): an answer holding one is copied, never handed out
	assert run_cx('[\$count [?for [in \$i [\$range 1 10000]] [yield [?if [= [\$mod \$i 2] 0] [then \$i] [else ()]]]]]') == '5000'
	// a per-item inner comprehension past the hand-out length, twice at one depth
	assert run_cx('[\$count [?for [in \$i [\$range 1 3]] [yield [?for [in \$j [\$range 1 5000]] [yield \$j]]]]]') == '3'
	assert run_cx('[\$last [?for [in \$i [\$range 1 3]] [yield [\$count [?for [in \$j [\$range 1 5000]] [yield [\$string \$j]]]]]]]') == '5000'
	// a range stepping down, and a bind after the generator
	assert run_cx('[\$count [?for [in \$i [\$range 10000 1 -1]] [= \$k [* \$i 2]] [yield \$k]]]') == '10000'
}
