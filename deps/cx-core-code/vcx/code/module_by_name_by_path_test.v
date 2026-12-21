module code

import os
import time

// module_by_name_by_path_test.v — https://github.com/cx-home/cx-core-code/issues/390
// (K5 of design-core390a's DESIGN, issuecomment-7519893363). #390 read a 19x gap
// between a def of the EMBEDDED connector called by name and "the same" def by
// path; the cause was two different texts (the kit embedded an older connector),
// not the route. This test guards the route itself: one def of a bundled module,
// called by its registered name and called from the module's OWN registered text
// written to a file and imported by path, costs the same a call — the bytes it
// allocates within 5 %, and the wall within 1.25x (a route that copied or rebuilt
// module state at each call reads many times that, as #390's 19x did).
//
// The def: cx-stdlib/diagram's code-class — a pure def that walks the module's
// code-rules table (a private sibling building an element) on every call, the
// shape of the connector's adapter lookup.

const mbp_calls_small = 40
const mbp_calls_big = 440

fn mbp_program(lib string, n int) string {
	return "[?lib '${lib}' as=dg]\n" +
		'[\$count [?for [in \$i [\$range 0 ${n}]] [where [= [\$dg:code-class "if"] [\$dg:code-class "if"]]] [yield \$i]]]'
}

// mbp_run answers (result, bytes, ns) of one program run in this thread.
fn mbp_run(prog string) (string, u64, i64) {
	a0 := gc_thread_allocated()
	t0 := time.sys_mono_now()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	ns := i64(time.sys_mono_now() - t0)
	return got.trim_space(), gc_thread_allocated() - a0, ns
}

// mbp_per_call is the bytes and the least wall a call of the route `lib`:
// the big run less the small run, over the calls between them (two calls of
// the def an iteration), wall the least of `rounds` pairs.
fn mbp_per_call(lib string, rounds int) (f64, f64) {
	small := mbp_program(lib, mbp_calls_small)
	big := mbp_program(lib, mbp_calls_big)
	// warm: the module's load, scope and first-call tables ($range is inclusive: n + 1 iterations)
	mbp_run(small)
	mut best := i64(-1)
	mut bytes := u64(0)
	for _ in 0 .. rounds {
		gs, as_, ts := mbp_run(small)
		gb, ab, tb := mbp_run(big)
		assert gs == '${mbp_calls_small + 1}', '${lib} small run: ${gs}'
		assert gb == '${mbp_calls_big + 1}', '${lib} big run: ${gb}'
		d := tb - ts
		if best < 0 || d < best {
			best = d
		}
		bytes = if ab > as_ { ab - as_ } else { u64(0) }
	}
	calls := f64(2 * (mbp_calls_big - mbp_calls_small))
	return f64(bytes) / calls, f64(best) / calls
}

fn test_a_bundled_def_costs_the_same_by_name_as_its_own_text_by_path() {
	caps_set_all()
	effects_trace_disable()
	table := new_seeded_module_table()
	src := table.registered_sources['cx-stdlib/diagram'] or {
		panic('cx-stdlib/diagram has no registered source')
	}
	dir := os.join_path(os.temp_dir(), 'cx-mbp-${os.getpid()}-${time.sys_mono_now()}')
	os.mkdir_all(dir) or { panic(err.msg()) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'diagram.cx')
	os.write_file(path, src) or { panic(err.msg()) }
	// the wall is read up to four times, each a fresh pair of the two routes:
	// under a loaded gate (12 test jobs and a relink beside it) one pair read
	// 1.27x with the bytes 3 B apart (cx-core-code#447). A route that copies
	// or rebuilds module state a call reads many times the bound on every pair.
	mut name_b, mut name_ns := mbp_per_call('cx-stdlib/diagram', 5)
	mut path_b, mut path_ns := mbp_per_call(path, 5)
	for _ in 0 .. 3 {
		if name_ns <= path_ns * 1.25 {
			break
		}
		println('code-class a call (read again): by name ${name_ns:.0f} ns; by path ${path_ns:.0f} ns')
		path_b, path_ns = mbp_per_call(path, 5)
		name_b, name_ns = mbp_per_call('cx-stdlib/diagram', 5)
	}
	println('code-class a call: by name ${name_b:.0f} B ${name_ns:.0f} ns; by path ${path_b:.0f} B ${path_ns:.0f} ns')
	assert name_b > 0 && path_b > 0
	lo := if name_b < path_b { name_b } else { path_b }
	hi := if name_b < path_b { path_b } else { name_b }
	assert hi <= lo * 1.05, 'bytes a call differ by more than 5 %: by name ${name_b:.0f} B, by path ${path_b:.0f} B'
	assert name_ns <= path_ns * 1.25, 'by name ${name_ns:.0f} ns a call vs by path ${path_ns:.0f} ns (bound 1.25x)'
}
