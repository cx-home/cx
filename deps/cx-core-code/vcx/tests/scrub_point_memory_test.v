module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// scrub_point_memory_test.v — cx-private#1924 cut 4b: a loop whose step
// builds a large value, written as anything but the dead-accumulator fold,
// held the previous step's value in stale slots of the frames the next step
// re-enters (the collector scans stacks conservatively): the fold's own scrub
// (cx-private#1869) covered the fold alone. The evaluator's scrub points
// (scrub_point: a comprehension's next item, a def's call) now zero the dead
// stack below them after a quarter megabyte of allocation, so a [?for] over
// the same parse holds one document at a time, as the fold does.
// Measured on box-2 (fork d6590472e9), VGC_CM=0, a 20,000-record JSON text
// parsed 30 times: before (cx-core-code b6bf6c01 -O2) one parse 26.3 MB, the
// fold 41.2 MB, the [?for] 63.5-64.0 MB (1.55x the fold); with scrub_point
// (cx-dev) one 27.8 MB, the fold 43.2 MB, the [?for] 38.1-45.4 MB.
// A recursive def over the same parse reads 63.8 -> 55.5 MB: not yet at the
// fold (open on #1924; no assertion here until it is).
// Peaks from getrusage(RUSAGE_CHILDREN), as fold_dead_acc_memory_test.v reads
// them: each later read is the largest child so far, so the [?for]'s bound is
// read against the fold's.

const doc_def = "[?def doc () [\$concat '[' [\$str:join [?for [in \$k [\$range 1 20000]] [yield [\$concat '{\"id\":' [\$string \$k] ',\"name\":\"customer ' [\$string \$k] '\",\"tags\":[\"a\",\"b\"]}']]] ','] ']']]"

const libs = "[?lib 'cx-stdlib/json' as=json] [?lib 'cx-stdlib/strings' as=str] "

fn child_peak(prog string) i64 {
	cx := testenv.cx_bin()
	// VGC_CM=0: every cycle stops the world, so the peak follows the
	// allocation sequence alone (FLAKE-1)
	res := os.execute('CX_NATIVE=0 VGC_CM=0 ${os.quoted_path(cx)} -e ${os.quoted_path(libs + doc_def + ' ' + prog)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	assert res.output.trim_space() == '20000', 'unexpected answer: ${res.output}'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN: the largest child so far
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	return $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
}

fn test_a_for_over_a_large_parse_holds_one_document_as_the_fold_does() {
	fold := child_peak('[?let [= \$t [\$doc]] [\$count [?reduce [\$range 1 30] [using [?fn (\$prev \$i) [\$json:parse \$t]]] [init null]]]]')
	looped := child_peak('[?let [= \$t [\$doc]] [\$nth [?for [in \$i [\$range 1 30]] [yield [\$count [\$json:parse \$t]]]] 30]]')
	assert looped < fold * 6 / 5, 'a [?for] over 30 parses of a 20,000-record text peaked at ${looped} B resident, the dead-accumulator fold at ${fold} B (bound: under 1.2x; 1.55x when the previous document stayed named on the stack)'
}
