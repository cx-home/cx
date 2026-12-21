module main

import os
import testenv

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// worker_chain_memory_test.v — cx-private#2056's worker-chain-channels row
// (cx-core-code#116's program: a chain of N relay workers over rendezvous
// channels). The bar is parity with Python 3.12 (threading + queue.Queue
// (maxsize=1)) at the 5 % memory margin (the operator's ruling ASKS-1119 3, 11-19):
// box-1's rerun read cx at 1.76x Python's peak RSS at N = 4,000 and 1.69x at
// 10,000. On box-2 (macOS arm64, 16 KB pages) Python's chain costs 41.0 KB of
// peak RSS a worker (178.5 MB at 4,000, 424.5 MB at 10,000, 14.5 MB at 1);
// cx at 06632e47c cost 55 KB (231 / 523 MB): a parked worker's stack is two
// pages to Python's one, each spawn copied the program's closures tables
// (~2 KB each) and flattened bindings, and each thread took a vgc arena tail of
// its own (~10 KB). The bound: the chain's peak RSS at N = 4,500 at most
// Python 3.12's on the same box + 5 % (box-2, macOS arm64: 199.0 MB at 4,500,
// so 209 MB; 4 KB-page boxes read lower). Red before the fix: 281 MB.
const parity_bound = i64(209_000_000)

fn chain_prog(n int) string {
	return '[?def relay impure (\$l \$r) [?send [?receive from=\$r] to=\$l]]
[?wait-for worker=[?worker name="m" [body
  [?let [= \$left [?channel name="L" buffer=0]]
        [= \$right [?reduce [\$range 1 ${n}]
                    [using [?fn (\$l \$i)
                      [?let [= \$r [?channel name=[?str "c{\$i}"] buffer=0]]
                            [= \$w [?worker name=[?str "relay{\$i}"] [body [\$relay \$l \$r]]]]
                        \$r]]]
                    [init \$left]]]
        [= \$f [?worker name="first" [body [?send 1 to=\$right]]]]
    [?receive from=\$left]]]]]
'
}

// the largest child's peak RSS so far, in bytes (RUSAGE_CHILDREN)
fn children_peak() i64 {
	mut ru := C.rusage{}
	assert C.getrusage(-1, &ru) == 0
	return $if macos { ru.ru_maxrss } $else { ru.ru_maxrss * 1024 }
}

fn run_chain(cx string, dir string, n int) i64 {
	f := os.join_path(dir, 'chain${n}.cx')
	os.write_file(f, chain_prog(n)) or { panic(err) }
	res := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(f)}')
	assert res.exit_code == 0, 'chain ${n} failed: ${res.output}'
	assert res.output.trim_space() == '1', 'chain ${n} answered ${res.output}'
	return children_peak()
}

fn test_a_4500_worker_chain_peaks_within_5_percent_of_python() {
	// the release build (vcx/target/cx), the product the row measures: the dev
	// build's walker frames run a parked worker's stack to ~98 KB
	cx := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.is_file(cx) {
		testenv.skip_lane('missing prerequisite: vcx/target/cx (make build-vcx) — the row reads the release build')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_worker_chain_mem_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	peak := run_chain(cx, dir, 4500)
	assert peak <= parity_bound, 'the 4,500-worker chain peaked at ${peak} B resident; Python 3.12 + 5 % is ${parity_bound} B (cx ${cx})'
}
