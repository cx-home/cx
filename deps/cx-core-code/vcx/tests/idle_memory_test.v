module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// idle_memory_test.v — letter #1813 §22 (gap-015-idle-memory), cx-core-code#99:
// a program that imports nothing holds less than 16 MB (Python 3.12 idles at
// about 13 MB). The figure is the CLI PROCESS's, so it is measured out of
// process: `cx -e 1` runs to completion as a child, and the kernel's record of
// the largest resident set any waited-for child reached (getrusage
// RUSAGE_CHILDREN — the child here and the shell that starts it) answers its
// peak. The corpus case prof-036 measured with [$prof:mem-snapshot] INSIDE the
// grader, after the file's other cases had run, so it read the runner's heap,
// not an idle program's — gate=advisory, naming a closed issue (#63), the
// advisory-audit red #99 reports. It left the corpus for this test.

const idle_budget_bytes = i64(16_000_000)

fn test_an_empty_program_idles_under_16_mb() {
	cx := testenv.cx_bin()
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e 1')
	assert res.exit_code == 0, 'cx -e 1 failed: ${res.output}'
	assert res.output.trim_space() == '1'
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	assert peak < idle_budget_bytes, 'an empty program peaked at ${peak} B resident (budget ${idle_budget_bytes} B; cx ${cx})'
}
