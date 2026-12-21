module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// lib_load_memory_test.v — cx-core-code#124: a `[?lib]` costs what the module
// needs, not a multiple of it. `[?lib 'cx-stdlib/strings']` (66 one-line native
// forwards) added 3.4 MB to a one-binding program's peak resident set where
// Python's `import string` adds 1.2-1.4 MB: every def's closure was copied into
// three closure tables per import (a 464-byte value, each table grown 1.125x at a
// time), the module's parse was copied into the process cache on its first and
// only load, and the purity checker cloned the builtin table per module.
//
// Measured out of process, as idle_memory_test.v measures the floor: the kernel's
// largest resident set of any waited-for child (getrusage RUSAGE_CHILDREN) after
// the plain program, then after the importing one — the second child is the
// larger, so the second reading is its peak. The budget is the difference:
// 3.4 MB before this fix, 2.8 MB after it on the V fork pin 792afb93c6, 1.9 MB
// on a V whose maps grow 2x (cx-home/v fix/core-mapgrow), 1.56 MB on the fork
// pin 75efae048c that carries it (cx-private release 3c2523d22). The bound is
// 2.2 MB; Python's `import string` is +1.2-1.4 MB on the same box.

const lib_load_budget_bytes = i64(2_200_000)

fn children_peak() i64 {
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	return $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
}

fn run_program(cx string, dir string, name string, src string) {
	path := os.join_path(dir, name)
	os.write_file(path, src) or { panic(err) }
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(path)}')
	assert res.exit_code == 0, '${name} failed: ${res.output}'
	assert res.output.trim_space() == '1', '${name}: ${res.output}'
}

fn test_a_stdlib_import_costs_under_twice_pythons() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-lib-load-memory-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	run_program(cx, dir, 'plain.cx', '[?let [= \$x 1] \$x]\n')
	plain := children_peak()
	run_program(cx, dir, 'strings.cx', "[?lib 'cx-stdlib/strings']\n[?let [= \$x 1] \$x]\n")
	with_lib := children_peak()
	assert plain > 0
	cost := with_lib - plain
	assert cost < lib_load_budget_bytes, "[?lib 'cx-stdlib/strings'] added ${cost} B to the peak resident set (${plain} -> ${with_lib}; budget ${lib_load_budget_bytes} B; cx ${cx})"
}
