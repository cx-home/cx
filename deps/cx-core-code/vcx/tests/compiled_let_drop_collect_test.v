module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// compiled_let_drop_collect_test.v — https://github.com/cx-home/cx-examples/issues/249
// (binary-trees 21 interpreted, bar: "peak memory within 5 %" of Python). The game's
// main builds, checks and drops its stretch tree in the first binding of a [?let]
// and builds the long-lived tree in the next. The binding answers a line of text:
// when it returns, everything it allocated is dead. The collector learned that
// only when the heap reached its goal, twice what it last marked — so the
// long-lived tree was laid out beside the dead stretch tree, not in its place: at
// 21 the two phases alone peaked at 276.2 MB (the stretch tree is 211 MB;
// Python's whole run 270.4 MB), before any [par] worker ran.
//
// A [?let] binding that allocated at least half of what the heap holds and
// answered a scalar collects as it returns. The program is those two bindings at
// 20: the stretch tree of depth 21 (2^21 pairs of 48 B, 101 MB), then the
// long-lived tree of depth 20 (50 MB). Read on cx-core-code interp-tier/pair-r3
// (box-2 macOS arm64): 141.4 MB resident where the stretch tree alone is ~110 MB.
// The peak is the child's, from getrusage(RUSAGE_CHILDREN) as in
// def_range_fold_memory_test.v; CX_NATIVE=0 is the row's arm and keeps the native
// tier's C compiler out of the children.

const ldc_budget_bytes = i64(124) * 1024 * 1024

const ldc_prog = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]\n' +
	'[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]\n' +
	'[?def main (\$n) [?let [= \$stretch [?str "stretch {[\$check [\$tree [+ \$n 1]]]}"]] [= \$long [\$tree \$n]] [?str "{\$stretch} long {[\$check \$long]}"]]]\n' +
	'[\$main 20]\n'

fn test_a_tree_dropped_by_a_let_binding_is_swept_before_the_next_binding_builds() {
	cx := testenv.cx_bin()
	path := os.join_path(os.temp_dir(), 'cx_let_drop_collect_${os.getpid()}.cx')
	os.write_file(path, ldc_prog) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	res := os.execute('env -u VGC_NEXT_GC_MB CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(path)}')
	assert res.exit_code == 0, '${res.exit_code} ${res.output#[-400..]}'
	assert res.output.trim_space().trim("'") == 'stretch 4194303 long 2097151', res.output
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0 // RUSAGE_CHILDREN
	// ru_maxrss is bytes on Darwin, kilobytes on Linux
	peak := $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
	assert peak > 0
	println('peak ${peak / 1048576} MB')
	assert peak < ldc_budget_bytes, 'the stretch tree and then the long-lived tree peaked at ${peak / 1048576} MB resident (budget ${ldc_budget_bytes / 1048576} MB: the stretch tree alone is ~110 MB; cx ${cx})'
}
