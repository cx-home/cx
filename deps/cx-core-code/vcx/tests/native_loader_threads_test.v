module main

// native_loader_threads_test.v — a unit is built once a process, and a load
// starts no thread of its own (https://github.com/cx-home/cx-core-code/issues/400,
// DESIGN-400 corrected). corpus_case_compiled_retention_test's module (300
// hot defs, one key each) graded with the native tier on, from a cold cache:
// native_build_first started a thread a unit load, every one of them waiting
// on the one serial build (the in-memory tcc compile's mutex, dyld's lock or
// the compiler), each holding its load's def and source, and the in-memory
// tier kept no table of what it had built, so the same 300 keys were compiled
// once a case (design-core398a, box-2: 3,587 OS threads and 3,600 in-memory
// builds after 12 cases). Bars: (a) the process's OS threads at the end of
// each grade (2 cases, then 10 more) under 20, the design's target; (b) when cx carries libtcc, the in-memory builds after 2 cases and
// after 12 at most the module's 300 defs + 8, one a key (main: 600 for the
// first two cases; the optimized libraries landing later took the rest).

import os
import time
import corpus
import code

#include <sys/resource.h>

struct C.rusage {
	ru_maxrss i64
}

fn C.getrusage(who int, usage &C.rusage) int

// nlt_peak_mb: this process's peak resident set, MB (macOS answers bytes, Linux KB)
fn nlt_peak_mb() i64 {
	mut ru := C.rusage{}
	C.getrusage(0, &ru)
	$if macos {
		return ru.ru_maxrss / (1024 * 1024)
	} $else {
		return ru.ru_maxrss / 1024
	}
}

const nlt_defs = 300
const nlt_rounds = 100
const nlt_thread_bar = 20 // DESIGN-400's target: OS threads under 20 at the end of a grade (today 3,587)
const nlt_build_slack = 8 // the driver's own units (one, run)

fn nlt_module_src() string {
	mut b := []string{}
	for i in 0 .. nlt_defs {
		b << "[?def f${i} pure [returns int] (\$x) [?let [= \$g [?fn (\$y) [+ \$y ${i}]]] [\$sum [?to-sequence [?for [in \$k [\$range 1 \$x]] [yield [\$g \$k]]]]]]]"
	}
	mut calls := []string{}
	for i in 0 .. nlt_defs {
		calls << '[\$f${i} 3]'
	}
	b << '[?def one pure [returns int] () [+ 0 ${calls.join(' ')}]]'
	b << '[?def run scope=public pure [returns int] () [\$sum [?to-sequence [?for [in \$j [\$range 1 ${nlt_rounds}]] [yield [\$one]]]]]]'
	return b.join('\n') + '\n'
}

fn nlt_answer() string {
	mut t := 0
	for i in 0 .. nlt_defs {
		t += 6 + 3 * i
	}
	return '${t * nlt_rounds}'
}

// nlt_suite: CASES cases of PROG, tagged so the native tier stays on (an
// 'interpreter' case turns it off, grade.v)
fn nlt_suite(dir string, name string, cases int, prog string, want string) string {
	path := os.join_path(dir, '${name}.cxd')
	mut cs := []string{}
	for i in 0 .. cases {
		cs << " [case id=${name}-${i} level=core gate=enforced grant='read'
  [tags native]
  [in-code [#
${prog}
#]]
  [out-text [#
${want}
#]]
 ]"
	}
	os.write_file(path, '[test-suite name=${name} ring=0\n${cs.join('\n')}\n]\n') or { panic(err) }
	return path
}

fn nlt_grade(path string) {
	o := corpus.grade_files(corpus.Options{
		suite:   'stdlib'
		file_ms: false
	}, [path])
	assert o.enforced.len == 0, 'a module case failed: ${o.enforced}'
}

// nlt_os_threads: this process's OS threads now (0 where it cannot be read)
fn nlt_os_threads() int {
	$if macos {
		r := os.execute('ps -M -p ${os.getpid()}')
		if r.exit_code != 0 {
			return 0
		}
		// a header line, then one line a thread
		return r.output.trim_space().split_into_lines().len - 1
	} $else {
		s := os.read_file('/proc/self/status') or { return 0 }
		for l in s.split_into_lines() {
			if l.starts_with('Threads:') {
				return l.all_after(':').trim_space().int()
			}
		}
		return 0
	}
}

// nlt_settled: the in-memory build count once it has stood still for a
// second (the builds a grade queued finish after it returns), at most 60 s
fn nlt_settled() u64 {
	mut last := code.native_tcc_mem_builds()
	mut still := 0
	for _ in 0 .. 600 {
		time.sleep(100 * time.millisecond)
		n := code.native_tcc_mem_builds()
		if n == last {
			still++
			if still >= 10 {
				break
			}
		} else {
			still = 0
			last = n
		}
	}
	return last
}

fn test_twelve_cases_of_one_module_build_each_key_once_on_no_thread_a_load() {
	dir := os.join_path(os.vtmp_dir(), 'nlt400_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// a cold cache: no library of these units is on disk
	os.setenv('XDG_CACHE_HOME', os.join_path(dir, 'cache'), true)
	m := os.join_path(dir, 'm400.cx')
	os.write_file(m, nlt_module_src()) or { panic(err) }
	prog := "[?lib '${m}' as=m] [\$m:run]"
	two := nlt_suite(dir, 'two', 2, prog, nlt_answer())
	ten := nlt_suite(dir, 'ten', 10, prog, nlt_answer())
	t0 := nlt_os_threads()
	nlt_grade(two)
	t2 := nlt_os_threads()
	b2 := nlt_settled()
	nlt_grade(ten)
	t12 := nlt_os_threads()
	b12 := nlt_settled()
	qp := code.native_loader_queued_peak()
	println('[native-loader-threads] OS threads before ${t0}, after 2 cases ${t2}, after 12 ${t12} (bar under ${nlt_thread_bar}); in-memory builds after 2 cases ${b2}, after 12 ${b12}; queued source records at most ${qp}; peak resident ${nlt_peak_mb()} MB')
	if t0 > 0 {
		worst := if t2 > t12 { t2 } else { t12 }
		assert worst < nlt_thread_bar, 'a corpus grade of one module left ${worst} OS threads at its end (${t0} before the first; after 2 cases ${t2}, after 12 ${t12}; bar under ${nlt_thread_bar}): a load starts a thread of its own'
	} else {
		println('skip: native_loader_threads_test: no thread count on this system')
	}
	if b12 > 0 {
		assert b2 <= nlt_defs + nlt_build_slack && b12 <= nlt_defs + nlt_build_slack, 'the in-memory tier built ${b2} units for 2 cases and ${b12} for 12 of a module of ${nlt_defs} defs (bar ${nlt_defs + nlt_build_slack}, one a key): a key is built once a load, not once a process'
	} else {
		println('skip: native_loader_threads_test: no in-memory build here (this build carries no libtcc)')
	}
	// DESIGN-400 addendum 1 step 1: the loader queue keeps one record a key, its source once;
	// a load of a key already queued or building waits on that record (twelve cases queued
	// 3,300 records, each with its def and ~23 KB source, while case 1's units compiled)
	assert qp <= nlt_defs + nlt_build_slack, 'the loader queue held ${qp} source records at once for a module of ${nlt_defs} defs (bar ${nlt_defs + nlt_build_slack}, one a key): a load of a queued key queued its source again'
}
