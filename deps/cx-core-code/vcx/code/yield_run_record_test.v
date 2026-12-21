@[has_globals]
module code

import cx
import time

// yield_run_record_test.v — https://github.com/cx-home/cx-core-code/issues/443
// (DESIGN-443 S2: one run record a walk). A walk over a list, or over a bounded
// range, whose yield calls an impure native runs the yield compiled, one run an
// item. Each run made its record (CRun) afresh: the fields set one by one, the
// record copied, its slots and argument slots taken and zeroed, and what the
// previous item found copied in and out (cache_load / cache_store) — 64 of an
// item's 225 samples. The walk now keeps one record: an item resets what an
// item changes, and a bail drops it, so the next item builds a fresh one.
//
// g_eff_yrecs counts the records built (under g_kernel_probe).
// RED before the fix: 1,000 records for a walk of 1,000 items.

__global (
	// the calls the fake pack answered: an item's calls act once each
	ysr_acts int
)

fn ysr_native(name string, args []cx.Node) ?cx.Node {
	if !name.starts_with('ysr-') {
		return none
	}
	if args.len < 2 {
		return cx.mk_null()
	}
	ysr_acts++
	match name {
		'ysr-get' {
			return args[1]
		}
		'ysr-add' {
			return cx.mk_int(args[0].int_value() + args[1].int_value())
		}
		'ysr-pick' {
			// an err at the item args[1] names, else the item
			if args[0].int_value() == args[1].int_value() {
				return mk_err('cx-err:CXER0100', 'picked')
			}
			return args[0]
		}
		else {
			return none
		}
	}
}

fn ysr_setup() {
	caps_set_all()
	effects_trace_disable()
	ring2_builtin_register(ysr_native, 'ysr')
	ring2_impure_register(['ysr-get', 'ysr-add', 'ysr-pick'])
	ring2_args_unkept_register(['ysr-get', 'ysr-add', 'ysr-pick'])
	ring2_registry_seal()
}

struct YsrRun {
	got  string
	recs u64
	runs u64
	acts int
	// frames: the item frames the list walk took from the pool (DESIGN-443 S3)
	frames u64
	// steady: the items run without re-entering the walk's clauses (core#451)
	steady u64
}

fn ysr_run(prog string) YsrRun {
	ysr_setup()
	// a text of its own, so no other test's compiled yield answers
	p := prog.replace('UNIQ', 'u${time.now().unix_nano()}x${time.sys_mono_now()}')
	ysr_acts = 0
	g_kernel_probe = true
	g_eff_yrecs = 0
	g_for_item_frames = 0
	g_for_steady = 0
	r0 := compiled_def_runs()
	got := eval_code('', p, 'cx') or { 'ERR ${err.msg()}' }
	g_kernel_probe = false
	return YsrRun{
		got:  got.trim_space()
		recs: g_eff_yrecs
		runs: compiled_def_runs() - r0
		acts: ysr_acts
		frames: g_for_item_frames
		steady: g_for_steady
	}
}

fn test_a_list_walk_of_a_thousand_items_builds_one_run_record() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[\$count [?to-sequence [?for [in \$q [\$range 1 1000]] [yield [\$ysr-get "UNIQ" "k"]]]]]')
	assert r.got == '1000', r.got
	assert r.runs >= 1000, 'the yield did not run compiled (${r.runs} runs)'
	assert r.acts == 1000, '${r.acts} calls acted'
	assert r.recs == 1, 'a walk of 1,000 items built ${r.recs} run records (want 1)'
}

fn test_a_bounded_range_walk_builds_one_run_record() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[\$count [?to-sequence [?for [in \$q [\$range 1 5000]] [take 1000] [yield [\$ysr-get "UNIQ" "k"]]]]]')
	assert r.got == '1000', r.got
	assert r.acts == 1000, '${r.acts} calls acted'
	assert r.recs == 1, 'a range walk of 1,000 items built ${r.recs} run records (want 1)'
}

// every item reads its own binding, its own lets and the walk's free name; a let
// only some items reach is not the previous item's in the ones that do not
fn test_an_item_reads_nothing_of_the_item_before() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?let [= \$b 100] [?to-sequence [?for [in \$q [\$range 1 6]] [yield
  [?let [= \$u "UNIQ"] [= \$x [\$ysr-add \$q \$b]]
    [?if [= [% \$q 2] 0] [then [?let [= \$y [\$ysr-add \$x 1]] \$y]] [else \$x]]]]]]]')
	assert r.got == '(101, 103, 103, 105, 105, 107)', r.got
	assert r.acts == 9, '${r.acts} calls acted (want 9)'
	assert r.recs == 1, '${r.recs} run records (want 1)'
}

// the fifth item's second call answers an err: its run bails with one call made,
// the walker's re-run of THAT item reads both from its log — two calls an item,
// none twice — and the sixth item builds a fresh record
fn test_a_bail_drops_the_record_and_replays_its_own_item_only() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?to-sequence [?for [in \$q [\$range 1 10]] [yield
  [?let [= \$u "UNIQ"] [= \$x [\$ysr-add \$q 0]] [\$ysr-pick \$x 5]]]]]')
	assert r.got.starts_with('(1, 2, 3, 4, [err '), r.got
	assert r.got.ends_with(', 6, 7, 8, 9, 10)'), r.got
	assert r.acts == 20, '${r.acts} calls acted for 10 items of two (want 20)'
	assert r.recs == 2, '${r.recs} run records (want 2: the walk\'s, and one after the bail)'
}

// a walk in another walk's item has a record of its own
fn test_a_nested_walk_keeps_its_own_record() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?to-sequence [?for [in \$p [\$range 1 3]] [in \$q [\$range 1 4]] [yield [?let [= \$u "UNIQ"] [\$ysr-add [* \$p 10] \$q]]]]]')
	assert r.got == '(11, 12, 13, 14, 21, 22, 23, 24, 31, 32, 33, 34)', r.got
	assert r.acts == 12, '${r.acts} calls acted (want 12)'
	assert r.recs == 3, '${r.recs} run records (want 3: one an inner walk)'
}

// ── DESIGN-443 S3: one frame a walk ──
//
// Each item of a list walk took a frame from the pool, a copy of the walk's env
// over it, and gave the frame back. While the items' runs answer compiled, the
// next item is bound over the last one in the same frame and env
// (g_for_item_frames counts the frames taken). RED before: a frame an item.

fn test_a_list_walk_of_a_thousand_items_takes_one_frame() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[\$count [?to-sequence [?for [in \$q [\$range 1 1000]] [yield [\$ysr-get "UNIQ" "k"]]]]]')
	assert r.got == '1000', r.got
	assert r.acts == 1000, '${r.acts} calls acted'
	assert r.frames == 1, 'a walk of 1,000 items took ${r.frames} frames (want 1)'
}

// the fifth item bails: the walker evaluates it in that frame, and the sixth item
// takes a fresh one
fn test_a_bailed_item_ends_its_frame() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?to-sequence [?for [in \$q [\$range 1 10]] [yield
  [?let [= \$u "UNIQ"] [= \$x [\$ysr-add \$q 0]] [\$ysr-pick \$x 5]]]]]')
	assert r.got.starts_with('(1, 2, 3, 4, [err '), r.got
	assert r.got.ends_with(', 6, 7, 8, 9, 10)'), r.got
	assert r.acts == 20, '${r.acts} calls acted (want 20)'
	assert r.frames == 2, '${r.frames} frames (want 2)'
}

// the item and $_position are the item's own in every item, the filter's too (a
// further clause keeps a frame an item)
fn test_each_item_reads_its_own_binding_and_position() {
	if compiled_off_skip(@FN) {
		return
	}
	a := ysr_run('[?to-sequence [?for [in \$q (7, 8, 9)] [yield [?let [= \$u "UNIQ"] [\$ysr-add \$q [* 100 \$_position]]]]]]')
	assert a.got == '(107, 208, 309)', a.got
	b := ysr_run('[?to-sequence [?for [in \$q (6, 7, 8, 9)] [where [= [% \$q 2] 1]] [yield [?let [= \$u "UNIQ"] [\$ysr-add \$q [* 100 \$_position]]]]]]')
	assert b.got == '(107, 209)', b.got
	assert b.frames == 4, '${b.frames} frames under a filter (want 4)'
	c := ysr_run('[?to-sequence [?for [in \$q (6, 7, 8, 9)] [drop 1] [take 2] [yield [?let [= \$u "UNIQ"] [\$ysr-add \$q [* 100 \$_position]]]]]]')
	assert c.got == '(107, 208)', c.got
}

// green before and after: a function value an item answers keeps that item's
// binding, read after the walk is over
fn test_a_function_an_item_answers_keeps_its_own_items_binding() {
	r := ysr_run('[?let [= \$fs [?to-array [?for [in \$i [\$range 1 5]] [yield [?let [= \$x [\$ysr-add \$i 10]] [= \$u "UNIQ"] [?fn (\$k) [+ \$k [* 1000 \$i] \$x]]]]]]]
  [?to-sequence [?for [in \$f \$fs] [yield [\$f 0]]]]]')
	assert r.got == '(1011, 2012, 3013, 4014, 5015)', r.got
	assert r.acts == 5, '${r.acts} calls acted (want 5)'
}

// a pattern generator binds what its item has: no name of the item before
fn test_a_pattern_generator_keeps_a_frame_an_item() {
	r := ysr_run('[?to-sequence [?for [in {a: \$a, b: \$b} ({a: 1, b: 2}, {a: 3, b: 4})] [yield [?let [= \$u "UNIQ"] [\$ysr-add \$a \$b]]]]]')
	assert r.got == '(3, 7)', r.got
	assert r.acts == 2, '${r.acts} calls acted (want 2)'
}

// ── https://github.com/cx-home/cx-core-code/issues/451: a walk in its steady state ──
//
// What every item of such a walk asked again — the clause list, the cancellation
// and window checks, the yield's form, its compiled body — has one answer for the
// whole walk. Once an item has run compiled in the walk's kept record and frame,
// the items after it are bound and run directly (for_items_steady; g_for_steady
// counts them). RED before: no item is.

fn test_a_walk_in_its_steady_state_runs_its_items_directly() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[\$count [?to-sequence [?for [in \$q [\$range 1 1000]] [yield [\$ysr-get "UNIQ" "k"]]]]]')
	assert r.got == '1000', r.got
	assert r.acts == 1000, '${r.acts} calls acted'
	assert r.steady == 999, '${r.steady} items ran directly (want 999: all but the first)'
	assert r.frames == 1, '${r.frames} frames (want 1)'
	assert r.recs == 1, '${r.recs} run records (want 1)'
	assert r.runs >= 1000, '${r.runs} compiled runs (want 1,000)'
}

// the item, read twice, and its position are each item's own
fn test_a_steady_item_reads_its_own_binding_and_position() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?to-sequence [?for [in \$q (7, 8, 9, 10)] [yield [?let [= \$u "UNIQ"] [\$ysr-add [+ \$q \$q] [* 100 \$_position]]]]]]')
	assert r.got == '(114, 216, 318, 420)', r.got
	assert r.steady == 3, '${r.steady} items ran directly (want 3)'
}

// a name of the walk's outside is not the item: an item's own name read by an
// inner binding of the same name stays the inner one
fn test_a_steady_item_is_shadowed_by_the_yields_own_binding() {
	r := ysr_run('[?let [= \$z 5] [?to-sequence [?for [in \$q (1, 2, 3)] [yield [?let [= \$u "UNIQ"] [= \$w [\$ysr-add \$q \$z]] [= \$q 100] [\$ysr-add \$q \$w]]]]]]')
	assert r.got == '(106, 107, 108)', r.got
	assert r.acts == 6, '${r.acts} calls acted (want 6)'
}

// an item that bails in the steady state is the walker's, its calls made once;
// the next item takes a fresh frame and the one after it is direct again
fn test_a_steady_item_that_bails_is_walked_once() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?to-sequence [?for [in \$q [\$range 1 10]] [yield
  [?let [= \$u "UNIQ"] [= \$x [\$ysr-add \$q 0]] [\$ysr-pick \$x 5]]]]]')
	assert r.got.starts_with('(1, 2, 3, 4, [err '), r.got
	assert r.got.ends_with(', 6, 7, 8, 9, 10)'), r.got
	assert r.acts == 20, '${r.acts} calls acted (want 20)'
	// items 2-5 and 7-10
	assert r.steady == 8, '${r.steady} items ran directly (want 8)'
}

// a window or a bound on the walk keeps the clause walk's own count
fn test_a_bounded_walk_keeps_its_count() {
	a := ysr_run('[?to-sequence [?for [in \$q (6, 7, 8, 9)] [take 2] [yield [?let [= \$u "UNIQ"] [\$ysr-add \$q [* 100 \$_position]]]]]]')
	assert a.got == '(106, 207)', a.got
	assert a.acts == 2, '${a.acts} calls acted (want 2)'
	b := ysr_run('[\$first [?for [in \$q (6, 7, 8, 9)] [yield [?let [= \$u "UNIQ"] [\$ysr-add \$q 1]]]]]')
	assert b.got == '7', b.got
}

// a statement's walk holds no item and keeps the first err it met (a range is walked in place,
// for_bounded_range_walk; a list is this walk's)
fn test_a_discarded_walk_runs_its_items_directly() {
	if compiled_off_skip(@FN) {
		return
	}
	r := ysr_run('[?do [?for [in \$q (1, 2, 3, 4, 5, 6)] [yield [\$ysr-add \$q \$_position]]] "done"]')
	assert r.got == 'null', r.got
	assert r.acts == 6, '${r.acts} calls acted (want 6)'
	assert r.steady == 5, '${r.steady} items ran directly (want 5)'
	// the err of a steady item is the statement's, as the clause walk's is
	// (spaces where [take 6] stands, so the err's column is the same)
	e := ysr_run('[?do [?for [in \$q (1, 2, 3, 4, 5, 6)]          [yield [?let [= \$u "UNIQ"] [\$ysr-pick \$q 5]]]] "done"]')
	w := ysr_run('[?do [?for [in \$q (1, 2, 3, 4, 5, 6)] [take 6] [yield [?let [= \$u "UNIQ"] [\$ysr-pick \$q 5]]]] "done"]')
	assert e.got == w.got, 'direct ${e.got}, clause walk ${w.got}'
	assert e.acts == w.acts, 'direct ${e.acts} calls, clause walk ${w.acts}'
}
