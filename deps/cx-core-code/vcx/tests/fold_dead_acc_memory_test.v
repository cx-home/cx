module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// fold_dead_acc_memory_test.v — cx-private#1869 (json-codec 1 MB peak): a
// [?reduce] whose step never reads its accumulator — keep the last of n
// answers, the workload's timing loop — held the previous answer while the
// step built the next: as the accumulator handed to the step, and in stale
// slots of the frames the step re-enters at the same addresses (the collector
// scans stacks conservatively). The fold now drops the answer before the next
// step and zeroes the dead stack below its frame after a large step. The
// bound is relative to ONE build of the same answer, so it holds on every
// platform's allocator and build mode: the step's [?for] holds its yields and
// the shaped copy at once (~2x one answer), and the fold may hold no more.
// Measured on cx-core-code 02de4ee5 + this change (V fork c207ed3a80, box-2
// macOS arm64), VGC_NEXT_GC_MB=1, a 400,000-item array:
//   one build 32.2 MB (dev 33.6); 16 steps, walker and compiled, 63.5-63.8 MB
//   (dev 65.2-65.4) = 2.0x; before the change 123.9-130.0 MB = 4.0x.
// Peaks from getrusage(RUSAGE_CHILDREN) as in def_range_fold_memory_test.v —
// the one-build program runs first, so each later read is the largest child.

const step_body = '[?for [in \$k [\$range 1 400000]] [yield [+ \$k \$i]]]'

fn child_peak(prog string) i64 {
	cx := testenv.cx_bin()
	// VGC_CM=0: every cycle stops the world, so which cycle runs concurrently
	// (VGC_CM=2 picks by the last mark's wall time, which load stretches) never
	// moves the peak: the reading depends on the allocation sequence alone.
	res := os.execute('CX_NATIVE=0 VGC_CM=0 VGC_NEXT_GC_MB=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	assert res.output.trim_space() == '400000', 'unexpected answer: ${res.output}'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN: the largest child so far
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	return $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
}

fn test_a_fold_step_without_its_accumulator_holds_one_answer() {
	one := child_peak('[?let [= \$i 1] [\$count ${step_body}]]')
	// walker: the step calls a closure parameter, so the def stays on the walker
	walker := child_peak('[?def go impure (\$f) [?reduce [\$range 1 16] [using [?fn (\$prev \$i) [\$f \$i]]] [init null]]] [\$count [\$go [?fn (\$i) ${step_body}]]]')
	assert walker < one * 3, 'a walker fold whose step ignores its accumulator peaked at ${walker} B resident, one build of its answer at ${one} B (bound: under 3x; 4x when it held two answers)'
	// compiled: the top-level fold's step is in the compiled subset
	compiled := child_peak('[\$count [?reduce [\$range 1 16] [using [?fn (\$prev \$i) ${step_body}]] [init null]]]')
	assert compiled < one * 3, 'a compiled fold whose step ignores its accumulator peaked at ${compiled} B resident, one build of its answer at ${one} B (bound: under 3x; 4x when it held two answers)'
}
