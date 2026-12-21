@[has_globals]
module code

import cx

// stdlib_perf.v — `cx-stdlib/perf`: `[$perf:count $body]` runs a body and
// answers what it cost in counts, never in time (piece P1 of
// https://github.com/cx-home/cx-private/issues/2126, PATTERNS-2126 part 3).
// The growth and budget checks (pieces 2 and 3) judge these counts inside a
// merge, on a loaded box, so every count but `instructions` reads the same on
// every run of the same body:
//
//   steps         eval_node entries while the body runs, on the reference
//                 evaluator: a count arms the F4 evaluation budget (S6.2,
//                 EvalBudget, no limit) for the body's extent, and an armed
//                 budget turns the compiled, kernel and native tiers off — so
//                 the count does not move with a tier's warm-up (the kernel
//                 takes a def after kernel_min_runs runs) or with the box (the
//                 native tier needs a C compiler). Exact: the same on every
//                 run and every box. Under a budget already armed (an outer
//                 count, a pushdown) the count reads that budget's steps and
//                 its limits stay in force.
//   bytes         bytes allocated on the calling thread (gc_thread_allocated,
//                 cx-home/v#62), the collector's per-thread count.
//   flushes       durable flushes and
//   writes        write calls, counted where the platform makes them
//                 (perf_note_flush / perf_note_write: the store's journal,
//                 a file write).
//   refusals      fast-path refusals: native (a native def that bailed),
//                 column (the column engine) and tree (the tree lane), each
//                 its own attribute and their sum (perf_note_refusal).
//   instructions  processor instructions where the system gives them
//                 (cx_perf_count.c: macOS proc_pid_rusage, the process's;
//                 Linux perf_event_open, the thread's); left out elsewhere.
//                 Recorded, not exact.
//
// The answer: [perf-count steps=… bytes=… flushes=… writes=… refusals=…
// refusals-native=… refusals-column=… refusals-tree=… instructions=…
// [value <the body's answer>]]. A body that answers an err answers it as is.
//
// Off costs nothing: the step count is the budget's own (eval_node tests
// env.eval_budget already), so no hot path gains an instruction; the hooks
// test one global before any atomic add. Counts nest: an inner count's steps
// are inside the outer's. bytes are the reference evaluator's too.

#include "cx_perf_count.c"

fn C.cx_perf_instructions() i64

pub enum PerfRefusal {
	native
	column
	tree
}

__global g_perf_active = u64(0)
__global g_perf_flushes = u64(0)
__global g_perf_writes = u64(0)
__global g_perf_ref_native = u64(0)
__global g_perf_ref_column = u64(0)
__global g_perf_ref_tree = u64(0)

// g_perf_count_walker: a count runs the walker (the reference a test reads its
// steps against; https://github.com/cx-home/cx-core-code/issues/438 S2)
__global g_perf_count_walker = false

// perf_counting answers whether a count is open on any thread.
pub fn perf_counting() bool {
	return C.atomic_load_u64(voidptr(&g_perf_active)) != 0
}

// perf_note_flush counts n durable flushes (an fsync, a journal sync).
@[inline]
pub fn perf_note_flush(n int) {
	if g_perf_active != 0 {
		C.atomic_fetch_add_u64(voidptr(&g_perf_flushes), u64(n))
	}
}

// perf_note_write counts n write calls.
@[inline]
pub fn perf_note_write(n int) {
	if g_perf_active != 0 {
		C.atomic_fetch_add_u64(voidptr(&g_perf_writes), u64(n))
	}
}

// perf_note_refusal counts one refusal of a fast path.
@[inline]
pub fn perf_note_refusal(kind PerfRefusal) {
	if g_perf_active != 0 {
		match kind {
			.native { C.atomic_fetch_add_u64(voidptr(&g_perf_ref_native), 1) }
			.column { C.atomic_fetch_add_u64(voidptr(&g_perf_ref_column), 1) }
			.tree { C.atomic_fetch_add_u64(voidptr(&g_perf_ref_tree), 1) }
		}
	}
}

struct PerfMarks {
	bytes   u64
	flushes u64
	writes  u64
	native  u64
	column  u64
	tree    u64
	instr   i64
}

fn perf_marks() PerfMarks {
	return PerfMarks{
		bytes:   gc_thread_allocated()
		flushes: C.atomic_load_u64(voidptr(&g_perf_flushes))
		writes:  C.atomic_load_u64(voidptr(&g_perf_writes))
		native:  C.atomic_load_u64(voidptr(&g_perf_ref_native))
		column:  C.atomic_load_u64(voidptr(&g_perf_ref_column))
		tree:    C.atomic_load_u64(voidptr(&g_perf_ref_tree))
		instr:   C.cx_perf_instructions()
	}
}

fn perf_attr(name string, v u64) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(i64(v))
	}
}

// perf_count runs body under a step count and answers the counts.
fn perf_count(body cx.Node, mut env MatchEnv) cx.Node {
	if !is_fn_value(body) {
		return mk_err('cx-err:CXER0100', 'perf:count \$body is not callable: pass [?fn () …]')
	}
	armed := isnil(env.eval_budget)
	if armed {
		env.eval_budget = &EvalBudget{
			count_only: !g_perf_count_walker
		}
	}
	mut bud := unsafe { env.eval_budget }
	s0 := bud.steps
	C.atomic_fetch_add_u64(voidptr(&g_perf_active), 1)
	a := perf_marks()
	res := apply_fn_value(body, []cx.Node{}, mut env) or {
		if armed {
			env.eval_budget = unsafe { nil }
		}
		C.atomic_fetch_add_u64(voidptr(&g_perf_active), u64(-1))
		return mk_err(err.msg().all_before(': '), err.msg())
	}
	b := perf_marks()
	steps := bud.steps - s0
	if armed {
		env.eval_budget = unsafe { nil }
	}
	C.atomic_fetch_add_u64(voidptr(&g_perf_active), u64(-1))
	if is_err_value(res) {
		return res
	}
	native := b.native - a.native
	column := b.column - a.column
	tree := b.tree - a.tree
	mut attrs := [
		perf_attr('steps', steps),
		perf_attr('bytes', b.bytes - a.bytes),
		perf_attr('flushes', b.flushes - a.flushes),
		perf_attr('writes', b.writes - a.writes),
		perf_attr('refusals', native + column + tree),
		perf_attr('refusals-native', native),
		perf_attr('refusals-column', column),
		perf_attr('refusals-tree', tree),
	]
	if a.instr >= 0 && b.instr >= a.instr {
		attrs << perf_attr('instructions', u64(b.instr - a.instr))
	}
	return cx.mk_element(cx.Element{
		name:  'perf-count'
		attrs: attrs
		items: [cx.mk_element(cx.Element{ name: 'value', items: [res] })]
	})
}

// perf_count_native is the perf-count native: an arm of prof's env arm
// (prof_stdlib_builtin_env), whose slot declares the perf family, so a cx
// build whose closure names `$perf-` links it.
fn perf_count_native(args []cx.Node, mut env MatchEnv) cx.Node {
	if args.len != 1 {
		return mk_err('cx-err:CXER0100',
			'perf:count takes one argument, a body [?fn () …]; got ${args.len}')
	}
	return perf_count(args[0], mut env)
}
