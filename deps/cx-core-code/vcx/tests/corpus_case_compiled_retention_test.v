module main

// ── cx-core-code#387: a finished corpus case's compiled forms leave nothing reachable ──
//
// `cx corpus` of the connector corpus (714 cases, 712 of them `[?lib '<path>/connector.cx']`)
// marked 39 MB at collection 9 and 4,274 MB at collection 31, peaking at 7.6 GB, and held
// 56 MB with CX_COMPILED_DEFS=0 (box-2 12-08, the issue). The compiled lambda / comprehension /
// loop / clause caches (compiled_def.v: g_compiled_lambdas, g_compiled_fors, g_compiled_loops,
// g_planar_placed, g_prefix_bounded, g_fold_acc_dead; up to 4,096 entries each) key on AST
// addresses, and every entry holds its def scope (`ds &Scope`). eval_code and
// eval_code_streaming_opts empty them per top-level evaluation (compiled_caches_reset,
// cx-private#1873); the corpus runner evaluates each case through code.eval and never did, so
// every finished case's scope, its by-path modules and their compiled forms, stayed reachable.
//
// The reading is env_retention_test.v's (RS-31: absolute retained bytes against a stated
// bound, the minimum of three scrubbed readings; no re-measure, see the test fn): the
// bytes vgc marks after grading 2 cases and after 12, each case loading the same by-path
// module of 300 defs and calling every one a hundred times (each def builds a comprehension and
// a lambda; a hundred calls make it hot, so it is compiled and the address-keyed caches fill —
// called once, a def is never compiled and the test read nothing). Each case is tagged
// `interpreter` (the runner turns the native tier off for it): with the tier on, a hot by-path
// load also keeps its native units (~11 MB a case, a second root, read on the issue), which is
// not this fix's. Measured with this module, 2 vs 12 cases, box-2 12-08: core main 8 -> 23 MB
// marked (~1.5 MB a case), with the runner's reset 7 -> 7 MB. The scrub is a ONE-CASE corpus run, not eval_code —
// eval_code empties the caches itself and would hide the retention this test reads (each case is
// granted 'read' for its by-path [?lib], as a corpus case must be). The
// bound: one finished case may leave at most 512 KB reachable (main reads ~1.5 MB, the fix ~0).

import os
import corpus

const n_defs = 300

const rounds = 100

const retained_per_case_bound = i64(512 * 1024)

fn module_src() string {
	mut b := []string{}
	for i in 0 .. n_defs {
		b << "[?def f${i} pure [returns int] (\$x) [?let [= \$g [?fn (\$y) [+ \$y ${i}]]] [\$sum [?to-sequence [?for [in \$k [\$range 1 \$x]] [yield [\$g \$k]]]]]]]"
	}
	mut calls := []string{}
	for i in 0 .. n_defs {
		calls << '[\$f${i} 3]'
	}
	b << '[?def one pure [returns int] () [+ 0 ${calls.join(' ')}]]'
	// a hundred rounds make every def hot, so it is compiled (a def called once never is)
	b << '[?def run scope=public pure [returns int] () [\$sum [?to-sequence [?for [in \$j [\$range 1 ${rounds}]] [yield [\$one]]]]]]'
	return b.join('\n') + '\n'
}

// run_answer is what [$m:run] answers: f_i(3) = (1 + i) + (2 + i) + (3 + i) = 6 + 3i, summed over
// i, `rounds` times.
fn run_answer() string {
	mut t := 0
	for i in 0 .. n_defs {
		t += 6 + 3 * i
	}
	return '${t * rounds}'
}

fn write_suite(dir string, name string, cases int, prog string, want string) string {
	return write_suite_tagged(dir, name, cases, prog, want, 'interpreter')
}

// write_suite_tagged: write_suite with the cases' tag (cx-core-code#400: 'native' keeps the tier on)
fn write_suite_tagged(dir string, name string, cases int, prog string, want string, tag string) string {
	path := os.join_path(dir, '${name}.cxd')
	mut cs := []string{}
	for i in 0 .. cases {
		cs << " [case id=${name}-${i} level=core gate=enforced grant='read'
  [tags ${tag}]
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

fn grade(path string) corpus.Outcome {
	return corpus.grade_files(corpus.Options{
		suite:   'stdlib'
		file_ms: false
	}, [path])
}

fn live_bytes(scrub string) u64 {
	mut best := u64(0)
	for i in 0 .. 3 {
		o := grade(scrub)
		assert o.enforced.len == 0, 'the scrub case failed: ${o.enforced}'
		gc_collect()
		l := u64(gc_heap_usage().total_bytes)
		if i == 0 || l < best {
			best = l
		}
	}
	return best
}

fn reading(n int, two string, ten string, scrub string) (bool, string) {
	base := live_bytes(scrub)
	o2 := grade(two)
	assert o2.enforced.len == 0, 'a module case failed: ${o2.enforced}'
	after_two := live_bytes(scrub)
	o10 := grade(ten)
	assert o10.enforced.len == 0, 'a module case failed: ${o10.enforced}'
	after_twelve := live_bytes(scrub)
	per_case := (i64(after_twelve) - i64(after_two)) / 10
	msg := 'reading ${n}: base ${base} B, after 2 cases +${i64(after_two) - i64(base)} B, after 12 +${i64(after_twelve) - i64(base)} B: ${per_case} B per case (bound ${retained_per_case_bound})'
	println('[corpus-retention] ${msg}')
	return per_case <= retained_per_case_bound, msg
}

// ONE reading, not a re-measure: a second reading in the same process cannot see the retention
// again. The caches' maps keep their backing storage when emptied, so a second reading's entries
// overwrite the first one's slots and the footprint grows only once a process — on core main
// reading 1 read 1,565,153 B a case and a second reading 5,617 B, even over a fresh copy of the
// module from emptied caches (box-2 12-08). The one reading is already the minimum of three
// scrubbed readings at each point, and its margins are wide: main reads 3x the bound, the fix
// 33,202 B (1/16 of it).
fn test_a_finished_corpus_case_leaves_its_compiled_forms_unreachable() {
	dir := os.join_path(os.vtmp_dir(), 'ccr387_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	m := os.join_path(dir, 'm387.cx')
	os.write_file(m, module_src()) or { panic(err) }
	prog := "[?lib '${m}' as=m] [\$m:run]"
	two := write_suite(dir, 'two', 2, prog, run_answer())
	ten := write_suite(dir, 'ten', 10, prog, run_answer())
	scrub := write_suite(dir, 'scrub', 1, '1', '1')
	ok, msg := reading(1, two, ten, scrub)
	assert ok, 'a finished corpus case left its compiled forms reachable — ${msg}'
}

// ── cx-core-code#400: the same reading with the native tier on, from a cold cache ──
//
// A hot by-path load also kept its native units: native_build_first started a thread a unit
// load, each holding its load's def until the one serial build reached it, the same 300 units
// were built once a case, and each tcc-built def stayed on the swap list (g_native_sw) until its
// optimized library landed, minutes behind (9-11 MB a case, design-core398a's read). With one
// build a key and the swap list letting go of a finished program's defs (native_programs_dropped,
// at the runner's teardown), a finished case leaves at most the same 512 KB.
fn test_b_with_the_native_tier_on_a_finished_case_leaves_its_units_unreachable() {
	dir := os.join_path(os.vtmp_dir(), 'ccr400_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.setenv('XDG_CACHE_HOME', os.join_path(dir, 'cache'), true)
	m := os.join_path(dir, 'm400.cx')
	os.write_file(m, module_src()) or { panic(err) }
	prog := "[?lib '${m}' as=m] [\$m:run]"
	two := write_suite_tagged(dir, 'two', 2, prog, run_answer(), 'native')
	ten := write_suite_tagged(dir, 'ten', 10, prog, run_answer(), 'native')
	scrub := write_suite(dir, 'scrub', 1, '1', '1')
	ok, msg := reading(2, two, ten, scrub)
	assert ok, 'with the native tier on, a finished corpus case left its native units reachable — ${msg}'
}
