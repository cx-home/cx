module main

import os
import testenv

// async_many_futures_test.v — cx-core-code#113.
//
// 64 concurrent [?async] futures crashed the process (SIGSEGV / SIGBUS /
// `map.hash_fn is nil`): the fork collector's per-thread table was fixed at
// 64 and the 65th live thread ran UNREGISTERED — never suspended for the
// stop-the-world, never scanned for roots — so everything only it held was
// freed under it. 63 allocating futures (+ the main thread = 64) crashed
// 100 % of runs; 62 never did. The fork fix (cx-home/v fix/113-thread-cap)
// sizes every per-thread table by one 1024 constant and makes registration
// wait for a slot rather than leave a mutator unregistered.
//
// These rows run the allocating repro past the old cap, several times, and
// require the right answer every time: a crash is a non-zero exit or a
// missing `[out N]`.
//
// Each future builds 4,000 items, not 20,000 (cx-private#1917): what the rows
// need is collections while more than 64 futures are live, and 4,000 gives
// 5-8 such cycles a run (96 futures: 5, 256: 8; VGC_GCTRACE threads= past 64)
// against 11-17 at 20,000, for a fifth of the CPU. At 20,000 this file was
// the suite's wall: 267 s of runtime in a 292 s test-vcx-suite (gate 44).

fn repro(n int) string {
	return '[?let [= \$fs [?for [in \$w [\$range 1 ${n}]] [yield [?async [\$count [?for [in \$j [\$range 1 4000]] [yield [item [\$concat \'v\' \'w\' \'x\'] (\$j, \$w)]]]]]]]]\n' +
		'  [out [\$count [?for [in \$f \$fs] [yield [?await \$f]]]]]]\n'
}

fn run_many(label string, n int, runs int) {
	path := os.join_path(os.temp_dir(), 'cx_async_many_${label}_${os.getpid()}.cx')
	os.write_file(path, repro(n)) or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	mut bad := []string{}
	for i in 0 .. runs {
		r := os.execute('${testenv.cx_bin()} ${path}')
		if r.exit_code != 0 || r.output.trim_space() != '[out ${n}]' {
			bad << 'run ${i + 1}: exit ${r.exit_code}: ${r.output.trim_space()#[..120]}'
		}
	}
	assert bad.len == 0, '${n} concurrent allocating futures: ${bad.len}/${runs} runs failed (cx-core-code#113) —\n${bad.join('\n')}'
}

// 96 futures: past the old 64-slot table on every run (0/30 clean before the fix).
fn test_96_allocating_futures_ten_times() {
	run_many('96', 96, 10)
}

// 256 futures: the issue's second size (0/10 clean before the fix).
fn test_256_allocating_futures_three_times() {
	run_many('256', 256, 3)
}

// The issue's own repro (an integer reduce per future): it crashed 2/18 only
// when enough bodies overlapped; it must be clean every time.
fn test_64_integer_reduce_futures_ten_times() {
	path := os.join_path(os.temp_dir(), 'cx_async_many_int_${os.getpid()}.cx')
	os.write_file(path, '[?let [= \$fs [?for [in \$w [\$range 1 64]] [yield [?async [?reduce [\$range 1 20000] [using [?fn (\$a \$i) [+ \$a \$i]]] [init 0]]]]]]\n  [out [\$count [?for [in \$f \$fs] [yield [?await \$f]]]]]]\n') or {
		panic(err)
	}
	defer {
		os.rm(path) or {}
	}
	for i in 0 .. 10 {
		r := os.execute('${testenv.cx_bin()} ${path}')
		assert r.exit_code == 0 && r.output.trim_space() == '[out 64]', 'run ${i + 1}: exit ${r.exit_code}: ${r.output.trim_space()#[..120]}'
	}
}
