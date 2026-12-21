module main

// ── #1597: a finished program's env leaves nothing reachable ─────────────────
//
// The connector shard graded 591 cases in ONE process and paid 0.8 s for the
// first and 12–25 s for the last, RSS 0.83 → 6.34 GB: about 13 MB of the
// finished env's object graph stayed reachable to `-gc e`'s marker after every
// `[?lib 'cx-platform/connector']` load, and the collector's work grew with the
// heap it never returned. Under a tracing collector that zero-fills on
// allocation the same walk was flat at ~80 ms a case, which is the target
// shape: an evaluator whose per-program cost depends on how many programs the
// process ran before is a leak, whatever the grader does with it.
//
// This test pins the contract in RS-17's own words — the per-case cost must be
// FLAT — as ABSOLUTE retained bytes per env against a stated bound (RULED:
// RS-31, D62a), never a time and never a ratio. Twelve loads of the connector
// closure in twelve fresh envs, through the same `eval_code` entry the CLI and
// the C ABI run a program through; the bytes vgc marks after a forced
// collection are read after two loads and after twelve, and the per-env
// retention is the growth between those two readings divided by the ten envs
// that made it. On the tree before the teardown it read 10.3 MB per env
// (base 18.9 MB, +27.7 MB after two loads, +130.8 MB after twelve: 103.1 MB
// over ten envs, box-2 2026-09-22); after it, +29 KB after two and +1.5 KB after
// twelve — nothing per env. The bound, 1 MB per env, is a tenth of the
// measured leak. Measured with this reading on the fixed tree (box-2
// 2026-09-23, `v -stats test`, idle box): reading 1 read 1,453,724 bytes per
// env — a one-time +14.5 MB block that stayed reachable between load 2 and
// load 12 and then stopped growing (the block RS-17 notes, about one connector
// env) — and was re-measured; reading 2 read 322 bytes per env. That block is
// exactly what the re-measure below exists for: it sits in reading 2's base.
//
// Why not the ratio this test first asserted (twelve's growth over two's, want
// < 3.0): on a flat evaluator both numbers are kilobytes of noise and their
// quotient measures nothing — one trial read 243.6x on +1,488 bytes against
// +362 KB with no per-load growth in the data (D62's letter on #1591).
//
// Red on the tree before the env teardown, green after it; both readings are
// recorded in _gate_evidence/pipeline_1597/RESULTS.md.

//
// ── the READING, made robust under load (the post-merge runs of 2026-09-23) ──
// The storm on 684a12502 read 98.4× (+0.10 MB after two, +10.3 MB after
// twelve) and its serial retry +42.0 MB after twelve against a two that read
// nothing; the run on 17833a634 read +23.9 MB and +29.6 MB. None of that is
// retention. Measured on box-2 (load ~16–20), one process, a reading after
// every load: three back-to-back forced collections read the SAME +1.3…5.4 MB
// over the base, and so did the same three after 100 ms and after 1 s of
// sleep — then the next program ran and it was gone. The last connector
// load's env stays reachable from a stale stack slot or register the
// collector scans until another program overwrites it; a forced collection
// cannot shake it and neither can time. So every reading is now taken after a
// SCRUB — a trivial program through the same `eval_code` entry — and a forced
// collection, three times, the minimum kept: the same run read ±5 MB plain
// and ±0.02 MB scrubbed (one outlier +0.16 MB). A stale root only ever
// INFLATES a reading, so the minimum is the estimator.
//
// And a bound that fires is RE-MEASURED before it is believed, the shape
// scripts/gen_guide/playground/gen_examples.cx uses for a timing bound (#988):
// a second full reading — a fresh base, two loads, twelve — in the same
// process, judged against the SAME bounds, both readings printed. A finished
// env that stays reachable fails both: linear retention reads ~10 MB per env in
// either (the second base carries the first reading's twelve envs, and the
// second reading adds twelve more), while a one-time block that stayed
// reachable during reading 1 sits in reading 2's base. The bound is the same
// in both: 1 MB per env, against the 10.3 MB per env the leak read.

import time
import cx
import code
// cx-private#1581: a platform-group module ([?lib 'cx-platform/connector'])
// refuses at the import in an artifact that links no platform product (the
// cli / embed profile). The connector closure this test loads is a platform
// composition's, so the test links the platform products the way the
// platform cx does — xap composes them (modules_umbrella_test's shape).
import xap as _
// cx-core-code#72 step 3 (RULED: STREAM-1): `code` embeds no cx-platform/*
// source; the products register theirs from their init()s (xap imports them)
// and the front door registers the package repositories' (connector, sync,
// sso, flow, secrets, ux, agent's) from its module platform_sources, which the
// platform cx imports too — this test composes both the way it does.
import platform_sources as _

const connector_load = "[?lib 'cx-platform/connector'] 1"

// scrub_src is the smallest program the entry runs: it loads no module, and
// running it overwrites what the last connector load left on the stack.
const scrub_src = '1'

// live_bytes is what vgc marked in a forced collection after a scrub program,
// read three times and the minimum taken (see the header: a stale root
// inflates a reading, never deflates it).
fn live_bytes() u64 {
	mut best := u64(0)
	for i in 0 .. 3 {
		code.eval_code('', scrub_src, 'text') or { panic('scrub program failed: ${err}') }
		gc_collect()
		l := u64(gc_heap_usage().total_bytes)
		if i == 0 || l < best {
			best = l
		}
	}
	return best
}

// retained_per_env_bound is the most one finished env may leave reachable, in
// bytes: a tenth of the 10.3 MB per env the pre-teardown tree measured (see the
// header), and far above the ~0 bytes per env the fixed tree reads.
const retained_per_env_bound = i64(1024 * 1024)

// The connector shard runs in the PLATFORM artifact; this test binary links
// only Ring 1, and since cx-private#1581 a cx-platform/ import in an artifact
// no product registered into refuses at the import (CXER0213). One probe
// family registered here is what a product's init() does, so the loader reads
// this process as a platform artifact and the connector closure loads.
fn platform_probe(name string, args []cx.Node) ?cx.Node {
	return none
}

fn ensure_platform_artifact() {
	code.register_stdlib_builtin('envretentionprobe', platform_probe) or {}
}

fn load_once(label string) {
	ensure_platform_artifact()
	sw := time.new_stopwatch()
	out := code.eval_code('', connector_load, 'text') or { panic('connector load failed: ${err}') }
	assert out.trim_space() == '1'
	println('[env-retention] ${label} ms=${sw.elapsed().milliseconds()}')
}

// reading takes one full measurement from the process's current state — a
// base, two connector loads, ten more — and judges it. It returns whether the
// reading is within the bounds and the sentence that says why not.
fn reading(n int) (bool, string) {
	base := live_bytes()
	for i in 0 .. 2 {
		load_once('reading ${n} load ${i + 1}')
	}
	after_two := live_bytes()
	for i in 2 .. 12 {
		load_once('reading ${n} load ${i + 1}')
	}
	after_twelve := live_bytes()
	two := i64(after_two) - i64(base)
	twelve := i64(after_twelve) - i64(base)
	// Per env: the ten loads between the two readings, each in a fresh env
	// closed after its program (#1597's teardown). The first two loads' growth
	// is not divided in: it carries the one-time state of the first programs
	// after the warm load, which is not per-env retention.
	per_env := (i64(after_twelve) - i64(after_two)) / 10
	ok := per_env < retained_per_env_bound
	why := 'a finished env leaves its module graph reachable: ten more connector loads retained ${per_env} bytes per env (want < ${retained_per_env_bound}; the pre-fix leak read 10.3 MB per env) — #1597'
	shape := 'per-env ${per_env} want < ${retained_per_env_bound}'
	println('[env-retention] reading ${n} live base=${base} after-two=${after_two} (+${two}) after-twelve=${after_twelve} (+${twelve}) ${shape} → ${if ok {
		'within'
	} else {
		'OVER'
	}}')
	return ok, why
}

fn test_finished_envs_retain_nothing_across_connector_loads() {
	// One load populates the process-wide module parse cache (one entry per
	// module, by design); it is not this test's subject, so every base is
	// taken after it.
	load_once('warm')
	ok1, why1 := reading(1)
	if ok1 {
		return
	}
	println('[env-retention] re-measure: reading 1 is over its bound — a second full reading before believing it')
	ok2, why2 := reading(2)
	assert ok2, 'both readings over the bound — reading 1: ${why1}; reading 2: ${why2}'
}

// ── #1605: the collector alone frees a finished env it was never told about ──
//
// `close` above is the teardown a caller that KNOWS a program has finished
// performs. The allocator half of #1597's mechanism is #1605: vgc handed out
// recycled slots still holding their previous occupant's words beyond what
// the new object wrote (a `memdup`'d struct's tail past its size, an array's
// spare capacity past `len`), and its marker scans whole slots conservatively,
// so a live object born in a slot a dead env's object used to occupy kept that
// env's module graph reachable — and that env kept the one before it. RS-17
// fixes the per-case growth at the root; the root is the allocator, and an env
// nobody closes (a long-lived evaluator's forgotten one, a panicking case)
// must still die. So this test builds envs the way the fixtures grader does,
// evaluates the connector load in each, and never closes them.
//
// Measured as a SLOPE, robust to a transient root: the marked bytes are read
// after every load, and the growth is the minimum of the last three readings
// minus the minimum of the first three. After the fix a whole finished env
// (~12 MB for connector) is still sometimes rooted for a cycle by a stale
// stack or register word of the caller — one env, never a chain: 48 unclosed
// loads read flat to 1.5 KB in a scratch run (box-2 2026-09-23), while one
// level reading taken at a single moment read +11.6 MB. The minimum over three
// moments drops that transient; a chain, which only grows, survives it. The
// stack is scrubbed before each reading for the same reason.
//
// Before the fork fix (pin d51c31ccb, box-2 2026-09-23) the slope read
// connector +85.3 MB over eleven envs (7.75 MB per env) and audit +9.6 MB
// (0.87 MB per env); after it both read +0, every one of the fourteen readings
// identical. The bound, 8 MB, sits under a tenth of the pre-fix connector
// slope; audit is printed as a reading (its pre-fix slope is too small to
// separate from one transient env by 10×). Level readings of the same runs:
// _gate_evidence/pipeline_1605/RESULTS.md.

const audit_load = "[?lib 'cx-platform/audit'] 1"

@[noinline]
fn load_unclosed(src string, label string) {
	prog := cx.parse_program(src) or { panic('${label}: parse failed: ${err}') }
	mut env := code.new_env()
	v := code.eval(prog.body, mut env) or { panic('${label}: eval failed: ${err}') }
	out := code.render(v, 'text') or { panic('${label}: render failed: ${err}') }
	assert out.trim_space() == '1'
	// deliberately NO env.close(): the env simply goes out of scope
}

// scrub_stack overwrites the stack below the caller with zeroes, so a dead
// frame's word does not root the last env through the reading that follows.
@[noinline]
fn scrub_stack() u64 {
	mut buf := [4096]u64{}
	mut acc := u64(0)
	for i in 0 .. buf.len {
		acc += buf[i]
	}
	return acc
}

const unclosed_envs = 14

fn min3(r []u64, from int) u64 {
	mut m := r[from]
	for k in from + 1 .. from + 3 {
		if r[k] < m {
			m = r[k]
		}
	}
	return m
}

// unclosed_growth loads `src` in fresh unclosed envs and returns the slope
// reading described above.
fn unclosed_growth(src string, name string) i64 {
	ensure_platform_artifact()
	load_unclosed(src, '${name} warm')
	mut r := []u64{cap: unclosed_envs}
	for i in 0 .. unclosed_envs {
		load_unclosed(src, '${name} load ${i + 1}')
		scrub_stack()
		r << live_bytes()
	}
	first := min3(r, 0)
	last := min3(r, unclosed_envs - 3)
	grew := i64(last) - i64(first)
	println('[env-retention-unclosed] ${name} readings=${r}')
	println('[env-retention-unclosed] ${name} min(first 3)=${first} min(last 3)=${last} (+${grew}) over ${unclosed_envs - 3} envs, per-env=${grew / (unclosed_envs - 3)}')
	return grew
}

const unclosed_connector_bound = i64(8 * 1024 * 1024)

fn test_an_unclosed_finished_env_is_freed_by_the_collector_alone() {
	// both readings first, so a red run records both
	grew := unclosed_growth(connector_load, 'connector')
	unclosed_growth(audit_load, 'audit')
	assert grew < unclosed_connector_bound, '${unclosed_envs} unclosed connector envs grew ${grew} bytes marked (bound ${unclosed_connector_bound}): a recycled slot carries a dead env graph into the next — #1605'
}
