module main

import cx
import code
import os
import testenv

// perf_count_test.v — piece P1 of https://github.com/cx-home/cx-private/issues/2126
// (design-patterns-a, PATTERNS-2126 part 3): `[$perf:count $thunk]` runs a
// body and answers what it cost in counts, never in time — interpreter steps
// (eval_node entries on the calling thread), bytes allocated on the calling
// thread, durable flushes and write calls, fast-path refusals, and processor
// instructions where the system gives them. The checks of pieces 2 and 3
// (growth and budget rows) judge these counts inside a merge on a loaded box,
// so each count must read the same on every run of the same body: steps
// exactly, bytes within 1 %.

const pc_lib = "[?lib 'cx-stdlib/perf' as=perf] "

// a walk that builds, folds and calls a def: every kind of step the client's
// path takes, small enough for milliseconds
const pc_body = '[?def sq (\$x) [* \$x \$x]] [?def walk (\$n) [?let [= \$xs [?for-array [in \$i [\$range 1 \$n]] [yield [\$sq \$i]]]] [\$count \$xs]]] '

fn pc_eval(src string) string {
	out := code.eval_code('', src, 'text') or { panic('eval failed: ${err}\n${src}') }
	return out.trim_space()
}

// pc_attr reads `name=value` from the rendered perf-count element
fn pc_attr(rendered string, name string) i64 {
	key := ' ${name}='
	i := rendered.index(key) or { panic('no ${name} in ${rendered}') }
	rest := rendered[i + key.len..]
	mut j := 0
	for j < rest.len && (rest[j].is_digit() || rest[j] == `-`) {
		j++
	}
	return rest[..j].i64()
}

// pc_list reads a rendered list of ints, `[1, 2, 3]`
fn pc_list(rendered string) []i64 {
	return rendered.trim('[]').split(',').map(it.trim_space().i64())
}

fn pc_has(rendered string, name string) bool {
	return rendered.contains(' ${name}=')
}

fn pc_run(n int) string {
	return pc_eval(pc_lib + pc_body + '[\$perf:count [?fn () [\$walk ${n}]]]')
}

fn test_steps_are_equal_over_five_runs() {
	mut steps := []i64{}
	for _ in 0 .. 5 {
		r := pc_run(1000)
		assert r.starts_with('[perf-count'), r
		steps << pc_attr(r, 'steps')
	}
	println('perf_count: steps of a 1,000-item walk in 5 programs: ${steps}')
	assert steps[0] > 1000, 'a 1,000-item walk took ${steps[0]} steps'
	for s in steps {
		assert s == steps[0], 'steps over 5 runs: ${steps}'
	}
	// and five counts in one program: the second call of a def counts what the first did
	src := pc_lib + pc_body +
		'[?for-array [in \$k [\$range 1 5]] [yield [\$perf:count [?fn () [\$walk 1000]]]@steps]]'
	one := pc_eval(src)
	parts := pc_list(one)
	assert parts.len == 5, one
	for p in parts {
		assert p == steps[0], 'steps of five counts in one program: ${one} (five programs: ${steps[0]})'
	}
}

fn test_steps_grow_with_the_work() {
	a := pc_attr(pc_run(1000), 'steps')
	b := pc_attr(pc_run(2000), 'steps')
	// a linear walk: twice the items, about twice the steps (the fixed part is small)
	println('perf_count: steps at 1,000 / 2,000 items: ${a} / ${b}')
	assert b > a && b * 10 <= a * 22, 'steps at 1,000 ${a}, at 2,000 ${b}'
}

fn test_bytes_are_within_one_percent_over_five_runs() {
	mut bytes := []i64{}
	for _ in 0 .. 5 {
		bytes << pc_attr(pc_run(1000), 'bytes')
	}
	mut lo := bytes[0]
	mut hi := bytes[0]
	for x in bytes {
		if x < lo {
			lo = x
		}
		if x > hi {
			hi = x
		}
	}
	assert lo > 8000, 'a 1,000-item array allocated ${lo} bytes'
	println('perf_count: bytes in 5 programs: ${bytes}, spread ${f64(hi - lo) * 100.0 / f64(lo):.3f} %')
	assert (hi - lo) * 100 <= lo, 'bytes over 5 runs: ${bytes}'
	// five counts in one program: the first carries the program's one-time
	// work (a def's first call fills its caches, ~2 % of this body), the
	// next four are within 1 % of each other
	one := pc_list(pc_eval(pc_lib + pc_body +
		'[?for-array [in \$k [\$range 1 5]] [yield [\$perf:count [?fn () [\$walk 1000]]]@bytes]]'))
	assert one.len == 5, one.str()
	println('perf_count: bytes of 5 counts in one program: ${one}')
	rest := one[1..]
	mut lo2 := rest[0]
	mut hi2 := rest[0]
	for x in rest {
		if x < lo2 {
			lo2 = x
		}
		if x > hi2 {
			hi2 = x
		}
	}
	assert (hi2 - lo2) * 100 <= lo2, 'bytes of counts 2 to 5 in one program: ${one}'
}

fn test_the_answer_carries_the_body_value_and_every_counter() {
	r := pc_eval(pc_lib + pc_body + '[\$perf:count [?fn () [\$walk 10]]]')
	for name in ['steps', 'bytes', 'flushes', 'writes', 'refusals', 'refusals-native',
		'refusals-column', 'refusals-tree'] {
		assert pc_has(r, name), 'no ${name} in ${r}'
	}
	// the body's answer is the element's one child, [value …]
	assert r.ends_with('[value 10]]'), r
	$if macos || linux {
		// instructions where the system gives them (macOS proc_pid_rusage; Linux
		// perf_event_open, absent where the kernel refuses it — a container)
		$if macos {
			assert pc_attr(r, 'instructions') > 0, r
		}
	}
}

fn test_a_body_that_errs_answers_its_err() {
	// an err the body answers is the count's answer: the caller's railway sees it
	r := pc_eval(pc_lib + '[\$perf:count [?fn () [\$idiv 1 0]]]')
	assert r.contains('cx-err:') && !r.contains('perf-count'), r
	r2 := pc_eval(pc_lib + '[\$perf:count 7]')
	assert r2.contains('cx-err:'), r2
}

// the platform's write paths call code.perf_note_* (the store's flush, a
// file write); a probe stands in for them here
fn pc_probe(name string, args []cx.Node) ?cx.Node {
	match name {
		'pcprobe-io' {
			code.perf_note_write(3)
			code.perf_note_flush(1)
			code.perf_note_refusal(.native)
			code.perf_note_refusal(.column)
			code.perf_note_refusal(.column)
			code.perf_note_refusal(.tree)
			return cx.mk_int(1)
		}
		else {
			return none
		}
	}
}

fn test_flushes_writes_and_refusals_are_counted() {
	code.register_stdlib_builtin('pcprobe', pc_probe) or {}
	r := pc_eval(pc_lib + '[\$perf:count [?fn () [\$pcprobe-io]]]')
	assert pc_attr(r, 'writes') == 3, r
	assert pc_attr(r, 'flushes') == 1, r
	assert pc_attr(r, 'refusals-native') == 1, r
	assert pc_attr(r, 'refusals-column') == 2, r
	assert pc_attr(r, 'refusals-tree') == 1, r
	assert pc_attr(r, 'refusals') == 4, r
	// outside a count nothing is counted: a probe call between two counts
	// leaves the second count's figures its own
	r2 := pc_eval(pc_lib + '[\$pcprobe-io] [\$perf:count [?fn () 1]]')
	assert pc_attr(r2, 'writes') == 0, r2
	assert pc_attr(r2, 'refusals') == 0, r2
}

fn test_a_nested_count_is_inside_the_outer_one() {
	r := pc_eval(pc_lib + pc_body + '[\$perf:count [?fn () [\$perf:count [?fn () [\$walk 500]]]]]')
	outer := pc_attr(r, 'steps')
	inner := pc_attr(r[r.index('[value') or { panic(r) }..], 'steps')
	assert outer > inner && inner > 500, 'outer ${outer}, inner ${inner}: ${r}'
}

fn test_counters_are_off_outside_a_count() {
	_ := pc_run(10)
	assert !code.perf_counting(), 'a count left the counters on'
}

// The built cx answers [$perf:count …] (https://github.com/cx-home/cx-private/issues/2126,
// design-patterns-c 22:11 ET 12-08): a program run by the binary takes the routed builtin
// path (builtin_route_stages), which code.eval_code above does not; a route that sent
// 'perf-count' past the prof stage answered CXER0136 no callable "perf-count" there while
// every row above passed.
fn test_the_built_cx_answers_perf_count() {
	cx_path := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-2126-perf-count-cli-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'pc.cx')
	os.write_file(prog, "[?lib 'cx-stdlib/perf']\n[> [\$perf:count [?fn () [+ 1 2]]]@steps 0]\n") or {
		panic(err)
	}
	r := os.execute('${os.quoted_path(cx_path)} --allow-all ${os.quoted_path(prog)}')
	assert r.exit_code == 0 && r.output.trim_space() == 'true', 'the built cx (${cx_path}) answered rc=${r.exit_code}: ${r.output}'
}
