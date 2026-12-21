module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// def_range_fold_memory_test.v — cx-private#1886 (fasta): a [?reduce] over a
// call of a def whose body is an int [$range …] walks the range in place
// (0c8ae104), also when the fold runs walker-hosted. A step that calls a
// closure parameter (fasta's $step) keeps the enclosing def on the walker, and
// the hosted run reads the def's parameters as free names; the compiled fold
// refused a free-name argument, built the whole range eagerly, and the range
// stayed live for the walker's own streamed fold. Measured on cx-core-code
// 1aa2dc2a (V fork 66580d4028, box-2 macOS arm64) at 1,500,000 starts: the
// program below peaked at 75 MB resident with the pacer pinned at 1 MB
// (VGC_GCTRACE marked 34 MB); fasta 2.5M's marked set grew 3/6/11 MB at
// N = 1M/2.5M/5M. The program runs as a child under VGC_NEXT_GC_MB=1, so the
// peak is the live set plus the floor, not the pacer's headroom, read from
// getrusage(RUSAGE_CHILDREN) as in single_reader_memory_test.v.
// CX_NATIVE=0: RUSAGE_CHILDREN also counts the C compiler the native tier
// spawns on a cold ~/.cache/cx-native (cc peaks at ~46 MB), so a first run of
// a new native generator read as a 46 MB fold (landing gate, 2026-10-16).

const starts = 1_500_000

const fold_budget_bytes = i64(32_000_000)

fn test_a_hosted_fold_over_a_def_range_holds_constant_memory() {
	cx := testenv.cx_bin()
	prog := '[?def starts (\$n) [\$range 0 [- \$n 1] 60]] [?def go (\$step \$n) [?reduce [\$starts \$n] [using [?fn (\$a \$at) [\$step \$a \$at]]] [init 0]]] [\$go [?fn (\$a \$at) [+ \$a 1]] ${starts * 60}]'
	res := os.execute('CX_NATIVE=0 VGC_NEXT_GC_MB=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	assert res.output.trim_space() == '${starts}'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < fold_budget_bytes, 'a hosted fold over a def range peaked at ${peak} B resident (budget ${fold_budget_bytes} B; cx ${cx})'
}

// the same fold at the top level: a program's [?def] is also bound in the
// program scope under its own name, and the walker took that binding for a
// shadowing one and built the range (1,600,000 starts: 75 MB peak, VGC_GCTRACE
// marked 37 MB, on 1aa2dc2a)
fn test_a_top_level_fold_over_a_def_range_holds_constant_memory() {
	cx := testenv.cx_bin()
	prog := '[?def starts (\$n) [\$range 0 [- \$n 1] 1]] [?reduce [\$starts ${starts}] [using [?fn (\$a \$i) [+ \$a 1]]] [init 0]]'
	res := os.execute('CX_NATIVE=0 VGC_NEXT_GC_MB=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	assert res.output.trim_space() == '${starts}'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN: the largest child so far
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak < fold_budget_bytes, 'a top-level fold over a def range peaked at ${peak} B resident (budget ${fold_budget_bytes} B; cx ${cx})'
}
