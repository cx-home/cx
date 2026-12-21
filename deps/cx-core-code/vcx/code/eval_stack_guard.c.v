module code

import cx

// eval_stack_guard.c.v — V-side wiring for the native-stack headroom guard
// (#319; mechanism in cx_stack_guard.c).
//
// Non-tail cx recursion has no trampoline (only tail calls do, #60): every
// level of `[+ 1 [f …]]`-shaped recursion is a real C-stack cycle through
// eval_node → eval_cx_element → dispatch → run_closure_body → eval_tail —
// ~63 KB/level on a dev (-O0) build, ~8 KB/level under -Os. Before the guard,
// ~120 levels overflowed the default 8 MB stack and SIGSEGV'd (#319). eval_node
// (the single funnel every evaluation shape passes through) now probes the
// remaining headroom and, under the margin, returns the catchable value-form
// err `cx-err:CXER0272 E_STACK_EXHAUSTED` (spec/03-approved/core/code.md §9.4/§9.5 — the
// host-capability / runtime-environment range) instead of crashing. Value-form
// per §9.1 errors-are-values: it railway-propagates out and IS recoverable by
// [?fallback] / [?match] / [?with-error-hook] at any frame above.
//
// The margin must cover everything that can run below one probe before the
// next: the rest of the current level's chain (~63 KB dev), leaf builtin work
// (string ops, err construction), and the unwind itself (V result-path
// returns — no extra recursion). 1 MiB ≈ 16 dev-build levels of slack, so the
// probe fires while completion is still comfortably possible. Threads with
// tiny stacks (< 4 MiB, e.g. `ulimit -s 1024` runs) scale the margin down to
// size/4 so they keep proportional headroom instead of refusing every call.

#include "cx_stack_guard.c"

fn C.cx_stack_guard_remaining() usize
fn C.cx_stack_scrub(n usize)
fn C.cx_stack_scrub_kept(n usize)
fn C.cx_stack_scrub_last() usize
fn C.cx_stack_scrub_calls() usize
fn C.cx_scrub_call_n() usize
fn C.cx_scrub_call_note()
fn C.cx_caller_scrub_on() int
fn C.cx_call_scrub_mark() u64
fn C.cx_call_scrub_mark_set(v u64)
fn C.cx_scrub_deep() int
fn C.cx_scrub_deep_clear()
fn C.cx_stack_touched_below(n usize) usize
fn C.cx_scrub_mark() u64
fn C.cx_scrub_mark_set(v u64)
fn C.cx_scrub_cycle() u64
fn C.cx_scrub_cycle_set(v u64)
fn C.cx_scrub_pace(alloc u64, cycles u64, live u64, floor u64, cap u64, shift u32, live_shift u32) u64
fn C.cx_scrub_due() u64
fn C.cx_scrub_due_set(v u64)
fn C.cx_scrub_pace_cycle() u64
fn C.cx_scrub_pace_read(alloc u64, cycles u64, live u64, floor u64, cap u64, shift u32, live_shift u32)
fn C.cx_stack_guard_stack_size() usize
fn C.cx_call_depth_enter()
fn C.cx_call_depth_leave()
fn C.cx_call_depth() i64
fn C.cx_crun_enter()
fn C.cx_crun_leave()
fn C.cx_crun_guard() i64
fn C.cx_crun_set_guard(g i64)
fn C.cx_eff_open_enter()
fn C.cx_eff_open_leave()
fn C.cx_eff_open() i64
fn C.cx_eff_open_set(n i64)
fn C.cx_native_ext_enter()
fn C.cx_native_ext_leave()
fn C.cx_native_ext() i64
fn C.cx_crun_abort_note()
fn C.cx_crun_aborts() u64
fn C.cx_crun_plant_set(w u64)
fn C.cx_crun_plant_count() u64
fn C.cx_crun_plant_seen() u64
fn C.cx_crun_planting() int
fn C.cx_crun_scrub_note()
fn C.cx_crun_outer_note()
fn C.cx_crun_outer() u64
fn C.cx_crun_count_set(on int)
fn C.cx_crun_scrub_due(alloc u64, cycles u64, min_alloc u64, n usize, reach usize) usize
fn C.cx_crun_scrubs() u64
fn C.cx_crun_plant_now()
fn C.cx_crun_plant_check()
fn C.cx_let_base_push(a u64)
fn C.cx_fold_plant_set(w u64)
fn C.cx_fold_plant_count() u64
fn C.cx_fold_plant_rows() u64
fn C.cx_fold_plant_seen() u64
fn C.cx_fold_planting() int
fn C.cx_fold_plant_now()
fn C.cx_fold_plant_check(cyc u64)
fn C.cx_fold_stream_scrub_on() int
fn C.cx_fold_stream_scrub_reset()
fn C.cx_let_base_pop() u64

// crun_scrub_bytes — the dead stack the OUTERMOST compiled run's entry zeroes
// before the run opens its frames on it (cx-core-code#286): the outer
// CRun.exec_node frame (~2.5 KB at -O0) and the frames it calls first. A slot
// such a frame never writes in its call kept a start-up / parse / compile
// leftover written after the program-level scrub, and the leftover named a
// dropped 12 MB answer through every collection of the run (box-p-vr286r: the
// outer exec_node frame's fp_off 440-457). Not gated by scrub_point's
// allocation count: the leftover is whatever the last deep call wrote, and
// scrub_point was not due at the planted test's entry (64 KB not allocated, no
// collection since its last scrub) while its 1,860 planted copies stood.
// cx_stack_scrub_kept keeps the touched low page per thread, so a 16 KB
// memset is the cost an outermost run (run_compiled_y opens one a def call made
// from the walker); measured in the commit that adds it.
const crun_scrub_bytes = usize(16 * 1024)

// crun_scrub_min_alloc — this thread's allocation since its last entry scrub
// that brings the scrub due inside the range its entry scrubs zeroed
// (cx_crun_scrub_due, cx-core-code#296 / #385). Every frame under a re-entry is the previous step's, so a
// stale slot there names the last step's values; the scrub is for a deep step's
// leftover, and the collection that would read it brings the scrub due on its
// own (cx_crun_scrub_due's cycle clause). scrub_point's 64 KB here re-scrubbed
// a sql-roundtrips step of ~500 B every ~130 steps: 3,021 scrubs for 100,000
// statements against 1,504 before the entry scrub, the k=1 row 5.5 % behind
// the pre-scrub build (box-1 x3). At a megabyte, kid_scrub_min_alloc's bound, a
// stale slot names at most about the last megabyte between collections.
const crun_scrub_min_alloc = u64(1024 * 1024)

// crun_scrub_reach_bytes — the most dead stack an entry scrub zeroes when it
// reaches down to the floor of the range this thread's entry scrubs zeroed
// (cx_crun_scrub_due, cx-core-code#385): fold_scrub_bytes, a fold step's own
// bound; only the pages the thread has touched are written.
const crun_scrub_reach_bytes = fold_scrub_bytes

// crun_outer_enter opens a compiled run (C.cx_crun_enter). At the OUTERMOST
// run (no other open on this thread) it zeroes the dead stack under it first
// (cx-core-code#286) when the scrub is due (cx_crun_scrub_due,
// cx-core-code#296 / #385): always where its crun_scrub_bytes below are not
// inside the stack range this thread's entry scrubs zeroed since its marks;
// inside it, after a collection since the marks (with allocation since) or
// crun_scrub_min_alloc of this thread's allocation since them — a walker loop
// of small compiled steps re-enters at one position (a scrub a step cost
// sql-roundtrips a third of its CPU), and the connector walk's walker enters
// from hundreds of depths (a scrub at every change of position was 10.2 % of
// the walk row's CPU). A due scrub reaches down to the range's floor, at most
// crun_scrub_reach_bytes, so one covers the depths the walker enters from. A
// nested run opens on the outer run's own frames. A test's planted word
// (cx_crun_plant_now / cx_crun_plant_check) is written over that stack before
// the scrub and its surviving copies counted after it.
@[inline]
fn crun_outer_enter() {
	if C.cx_crun_guard() == 0 {
		C.cx_crun_outer_note()
		planting := C.cx_crun_planting() != 0
		if planting {
			C.cx_crun_plant_now()
		}
		rem := C.cx_stack_guard_remaining()
		if rem > crun_scrub_bytes + eval_stack_margin_bytes {
			room := rem - eval_stack_margin_bytes
			reach := if room < crun_scrub_reach_bytes { room } else { crun_scrub_reach_bytes }
			// cx-core-code#385 P3d: due at max(crun_scrub_min_alloc, 2 x scrub_point's due) —
			// the rule P3c gave walk_let_scrub. A thread P3a paced to a 1 MiB due paid a kept
			// scrub here and one in scrub_point every MiB; it now pays this one every 2 MiB. A
			// thread whose scrub_point has not paced keeps the megabyte; the collection clause
			// is unchanged; a stale slot names at most 2 MiB of allocation, <= 1/8 of the
			// >= 16 MiB live heap a 1 MiB due implies (P3a's live/16 term).
			mut min_alloc := crun_scrub_min_alloc
			due2 := 2 * C.cx_scrub_due()
			if due2 > min_alloc {
				min_alloc = due2
			}
			m := C.cx_crun_scrub_due(scrub_alloc_now(), gc_cycles(), min_alloc, crun_scrub_bytes,
				reach)
			if m != 0 {
				C.cx_stack_scrub_kept(m)
				C.cx_crun_scrub_note()
			}
		}
		if planting {
			C.cx_crun_plant_check()
		}
	}
	C.cx_crun_enter()
}

// crun_effect_refused (cx-core-code#176): an effect met inside a compiled run
// whose bail re-runs on the walker — note the abort (the run bails at its
// end, whatever the refused call's caller made of the refusal) and answer
// true, so the caller refuses before the effect acts.
@[inline]
fn crun_effect_refused() bool {
	if C.cx_crun_guard() > 0 {
		C.cx_crun_abort_note()
		return true
	}
	return false
}

// cx_eval_stack_bytes — the stack `cx` evaluates on (gap-264, cx-private#1818
// §45, RULED: GAPS-1): cmd/main.v runs the whole CLI on a thread of this size
// and the code.cxd grader runs its cases on one, so a non-tail recursion
// reaches well past CPython's default 1000 frames before the guard below
// refuses (≈ 20 KB a simple level on a release build, ≈ 63 KB on -O0). A
// virtual reservation: only the pages a recursion touches are committed.
pub const cx_eval_stack_bytes = 256 * 1024 * 1024

// eval_stack_margin_bytes — headroom under which eval raises CXER0272.
const eval_stack_margin_bytes = usize(1024 * 1024)

const err_stack_exhausted = 'cx-err:CXER0272'

// eval_stack_low reports whether the current thread's remaining native stack
// is inside the guard margin. Armed lazily per thread (worker threads probe
// their own bounds); once armed the fast path is one TLS load + a compare.
// A thread whose bounds cannot be resolved reports usize max = never low
// (pre-#319 status quo, never a false positive).
@[inline]
fn eval_stack_low() bool {
	remaining := C.cx_stack_guard_remaining()
	if remaining >= eval_stack_margin_bytes {
		return false
	}
	// Inside the fixed margin — scale down for tiny stacks (< 4 MiB total):
	// proportional margin of size/4 keeps small-ulimit runs usable.
	total := C.cx_stack_guard_stack_size()
	if total != 0 && total < eval_stack_margin_bytes * 4 {
		return remaining < total / 4
	}
	return true
}

// mk_err_stack_exhausted builds the catchable E_STACK_EXHAUSTED err value. It
// names the call depth the recursion reached (cx-private#1839: the evaluating
// thread's cx calls in progress, a trampolined tail call no new level); no
// address or stack size, so a fixture reads the code and the wording.
fn mk_err_stack_exhausted() cx.Node {
	return mk_err(err_stack_exhausted, 'evaluation stack exhausted at call depth ${C.cx_call_depth()} — non-tail recursion too deep for this thread stack (code.md §7.7: the cx command admits at least 10,000 nested calls); rewrite the hot recursion tail-recursively (trampolined), iterate with [?for]/[?reduce], or raise the stack limit')
}

// err_eval_budget builds the THROWN E_EVAL_BUDGET_EXCEEDED error (F4/S6.2,
// spec/03-approved/core/code.md §9.4 — the 0270–0279 runtime-environment band, sibling
// of 0272). Deterministic message: the conjunct + the configured limit only.
// Thrown (EvalError), not an err value — a value-form refusal is collectable
// by the streamed iterator hot paths (measured); the thrown form
// short-circuits mechanically. Terminal in effect regardless of catching:
// the budget latches, so every further evaluation step re-refuses.
fn err_eval_budget(conjunct string, limit u64) EvalError {
	return EvalError{
		code:    'cx-err:CXER0273'
		message: 'evaluation budget exceeded: ${conjunct} limit ${limit} — the budgeted evaluation is over (every further step re-refuses); raise the operator limit or narrow the computation'
	}
}

// fold_scrub_bytes — the dead stack a fold zeroes below its own frame, at most
// (only the pages the thread has touched are zeroed: cx_stack_scrub), before
// its next step when the step it just ran allocated fold_scrub_min_alloc or
// more (cx-private#1869): deeper than a 1 MB JSON parse's call path from a
// fold step (~40 KB at -Os, ~8x that at -O0), and a few microseconds of
// memset against a step that allocated at least a quarter megabyte.
const fold_scrub_bytes = usize(256 * 1024)

const fold_scrub_min_alloc = u64(256 * 1024)

// scrub_point_min_alloc — the allocation by THIS thread since its last scrub that brings
// scrub_point's scrub due (cx-home/v#62). A server's handler builds a few KB a request: at a
// quarter megabyte its dead stack named the last few dozen requests' values at each collection,
// and the scrub counted on every thread's allocation before (gc_total_allocated: 256 KB / k of
// its own at k mutators, ~9 KB at k=28) held http-json-echo k=28 C=256 about 1 MB under it
// (misc-epic-74/-75). At 64 KB a handler scrubs every dozen requests or so; a batch worker that
// builds a 1 KB document per unit pays a 256 KB memset per 64 KB of its own work, a quarter of
// what the process-wide count cost it at k=4 and a seventh at k=28. fold_scrub_after_step keeps
// fold_scrub_min_alloc and the process-wide count (fold_alloc_now): a fold's step is one value.
//
// It is a FLOOR (https://github.com/cx-home/cx-core-code/issues/385): scrub_point's due bytes
// are the smaller of what this thread allocates per collection cycle / 8 (scrub_pace_shift) and
// the live heap after the last collection / 16 (scrub_pace_live_shift), held between this floor
// and scrub_pace_cap (P3a: the live term holds the due still while the pacer's headroom moves the
// cycle; box-p's bus loop, 17 MB live, read 250 KB..1 MB under the cycle term alone). A bus loop's evaluating thread allocated ~40 MB between two
// collections (138 in 10,000 publishes) and scrubbed 233 KB at every 64 KB of it — ~450 scrubs a
// collection, 6.3 a publish, 2.4-2.7 % of the thread in the memset; only the stale slots present
// at a collection cost memory. A thread that allocates 2 MB or less a cycle (a server's handler:
// tens of KB) reads exactly the floor, so http-json-echo keeps its peak. The C side's initial due
// (cx_scrub_due_v) is this floor.
const scrub_point_min_alloc = u64(64 * 1024)

// scrub_pace_cap — the most scrub_point's due bytes become: a stale slot names at most the
// thread's last megabyte, the standard the entry scrub and the kid scrub keep.
const scrub_pace_cap = u64(1024 * 1024)

// scrub_pace_shift — the cycle term: this thread's allocation per collection cycle >> 3 (/ 8).
const scrub_pace_shift = u32(3)

// scrub_pace_live_shift — the live term: the live heap after the last collection >> 4 (/ 16).
const scrub_pace_live_shift = u32(4)

// scrub_live_heap — the live heap after the last collection: gc_heap_usage()'s live bytes less
// what was allocated since that collection (the collector's marked bytes are not public; no
// cx-home/v change). Read once a cycle a thread (scrub_point reads it only when the cycle count
// moved). 0 with no collector that counts them.
fn scrub_live_heap() u64 {
	$if vgc ? {
		u := gc_heap_usage()
		live := u64(u.total_bytes)
		since := u64(u.bytes_since_gc)
		return if live > since { live - since } else { u64(0) }
	} $else {
		return 0
	}
}

// scrub_alloc_now — the scrubs' allocation count: the bytes THIS thread has
// allocated (gc_thread_allocated, cx-home/v#62). A stale slot names a value
// this thread built, so its own allocation is what brings a scrub due; the
// process-wide gc_total_allocated scrubbed each of k mutators k times as often
// and walked every thread's slot at every scrub point (template-render's CPU
// per unit 132 us at k=12, 238 us at k=28).
@[inline]
fn scrub_alloc_now() u64 {
	return gc_thread_allocated()
}

// fold_alloc_now — the fold scrub's allocation count (fold_scrub_after_step's
// baseline; the folds take their first one here): THIS thread's count, as
// scrub_alloc_now (cx-private#1923 §1): the process-wide count brought every
// [par k] worker's 256 KB scrub due k times as often as its own steps ask
// (json-codec 1 KB at k=28: ~10 % of the CPU in the memset, misc-epic-117). It
// was process-wide for the reason below; the fork now counts a large object in
// its thread's slot too, so the thread's count sees a step's large answer.
// Before that: A fold's step that
// builds one large answer — a big array or text — is carved straight from the
// heap and counted in the process-wide total only, never in its thread's slot,
// so on the thread's count the step moved almost nothing and its scrub never
// came due: the dead stack kept the previous step's answer named through the
// next step's collection (cx-home/v#62, train 57: a walker fold whose step
// ignores its accumulator peaked 69.3 MB against a bound under 61.8 MB,
// fold_dead_acc_memory_test; 18 MB before the thread count). A fold's scrub is
// due once a step, not a request, so its read of every thread's slot stays off
// a server handler's path; scrub_point keeps the thread's own count.
@[inline]
fn fold_alloc_now() u64 {
	return gc_thread_allocated()
}

// fold_scrub_after_step zeroes the dead stack below the calling fold's frame
// when the step since `alloc_base` (fold_alloc_now) allocated
// fold_scrub_min_alloc or more — so the next step's frames, which reuse the
// same addresses, do not hold the previous step's answer for the conservative
// stack scan — and answers the new allocation baseline. A small step skips the
// scrub: its stale slots name little. A step of kid_scrub_min_alloc (a megabyte)
// or more has its touched pages asked afresh (cx_stack_scrub): the kept scrub's
// cached lowest page is from before the step, and a step that ran deeper than
// the thread had been left its answer named below it — a 1 MB JSON document a
// build kept or dropped by the sizes of its frames
// (https://github.com/cx-home/cx-core-code/issues/466). One mincore (~4 us) a
// megabyte allocated at most; a smaller step keeps the cached answer.
@[inline]
fn fold_scrub_after_step(alloc_base u64) u64 {
	now := fold_alloc_now()
	if now - alloc_base >= fold_scrub_min_alloc {
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			if now - alloc_base >= kid_scrub_min_alloc {
				C.cx_stack_scrub(fold_scrub_bytes)
			} else {
				C.cx_stack_scrub_kept(fold_scrub_bytes)
			}
		}
	}
	return now
}

// FoldScrub — a streamed fold's own scrub marks (fold_scrub_stream,
// https://github.com/cx-home/cx-core-code/issues/431), kept in the fold's
// frame: `look` is this thread's allocation at the last row's look, `alloc` and
// `cycle` the allocation and the collection count at this fold's last scrub,
// `on` the collection clause (CX_FOLD_STREAM_SCRUB=0 turns it off: the control
// arm of the issue's profile-guided read). Not scrub_point's marks: a scrub
// point under the step would take the crossing and the fold's own scrub would
// never come due.
struct FoldScrub {
mut:
	look  u64
	alloc u64
	cycle u64
	on    bool
}

// new_fold_scrub — a fold's marks as it starts; the switch is read from the
// environment once and kept (cx_fold_stream_scrub_on): a getenv a fold scanned
// environ once per row of an inner [?reduce].
fn new_fold_scrub() FoldScrub {
	now := fold_alloc_now()
	return FoldScrub{
		look:  now
		alloc: now
		cycle: gc_cycles()
		on:    C.cx_fold_stream_scrub_on() != 0
	}
}

// fold_scrub_stream — a streamed fold's scrub point, once a row from the fold
// loop's own frame, after the pull's results are in the loop's locals and
// before the step is called: every frame below the loop is dead there
// (https://github.com/cx-home/cx-core-code/issues/431). The loop's two calls a
// row, the pull and the step, lay their frames over what the other left, and
// the only scrub on the path (scrub_point at invoke_closure_lx's top) zeroes
// below that frame, never the band between the loop and it: a word the pull
// left there in a slot the step's frames never write stayed named for the whole
// fold (csv bulk 200k's profile-guided pin: a dead 96 KB array backing, +2.1 MB
// peak). It zeroes fold_scrub_bytes of that dead stack when the step since the
// last row's look allocated fold_scrub_min_alloc or more (the rule
// fold_scrub_after_step keeps), or a collection ran since this fold's last
// scrub and the thread allocated since — scrub_point's standard: a stale slot
// lives for one collection at most. Two loads and a compare a row, at most one
// kept scrub a collection. A test's planted word (cx_fold_plant_now /
// cx_fold_plant_check) is written before the scrub and its copies counted after.
@[inline]
fn fold_scrub_stream(mut m FoldScrub) {
	planting := C.cx_fold_planting() != 0
	if planting {
		C.cx_fold_plant_now()
	}
	now := fold_alloc_now()
	if now - m.look >= fold_scrub_min_alloc
		|| (m.on && now != m.alloc && gc_cycles() != m.cycle) {
		m.alloc = now
		m.cycle = gc_cycles()
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			C.cx_stack_scrub_kept(fold_scrub_bytes)
		}
	}
	m.look = now
	if planting {
		C.cx_fold_plant_check(gc_cycles())
	}
}

// kid_scrub_min_alloc — what a compiled collection literal's or string's
// elements must allocate on this thread before the next element starts on
// scrubbed dead stack (kid_scrub_after, cx-private#2017). binary-trees' main
// builds, checks and drops its stretch tree (~80 MB) inside the first piece of
// a tuple, and the next piece runs the whole [par] phase on frames that
// re-enter the same stack: since exec_node's arms run in frames of their own
// (cx-private#1934), a stale slot of those frames kept naming the dropped
// tree, so every collection of the phase marked it (marked mean 59.6 -> 113.9
// MB, peak 327 -> 446-504 MB). At a megabyte a tree of pairs pays one
// quarter-megabyte memset per megabyte built under it, and a stale slot names
// at most about the last megabyte an element built.
const kid_scrub_min_alloc = u64(1024 * 1024)

// decl_scrub_min_alloc — what a run of top-level declaration forms must allocate on this
// thread before the top-level loop scrubs the dead stack ahead of the next one
// (eval_top_level_each, cx-core-code#142): a stale slot names at most about the last
// megabyte the declarations built, as kid_scrub_min_alloc bounds a literal's elements.
const decl_scrub_min_alloc = kid_scrub_min_alloc

// kid_scrub_after zeroes the dead stack below the calling arm's frame when
// this thread allocated kid_scrub_min_alloc or more since `alloc_base`
// (scrub_alloc_now) — the elements already evaluated are answers held in the
// arm's own frame or buffer, every frame below it is dead — and answers the
// new baseline (unchanged when no scrub was due, so small elements add up).
@[inline]
fn kid_scrub_after(alloc_base u64) u64 {
	now := scrub_alloc_now()
	if now - alloc_base >= kid_scrub_min_alloc {
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			C.cx_stack_scrub(fold_scrub_bytes)
		}
		return now
	}
	return alloc_base
}

// let_base_push / let_scrub — a compiled [?let]'s binding that may call a def
// (CN.lheavy: not cn_ru_pure) runs between them: the push keeps this thread's
// allocation count as the binding starts (cx_let_base, per thread, not a local
// of exec_node: a frame of every level of a compiled recursion, the wasm stack
// budget), and let_scrub zeroes the dead stack below the [?let]'s frame when
// the binding allocated kid_scrub_min_alloc (a megabyte) or more — every frame
// the binding's value ran on is dead, and a slot of them the next bindings'
// frames never write named whatever the binding made and dropped.
// binary-trees' main builds, checks and drops its stretch tree in a binding
// of its [?let] and the tree stayed marked through the whole run
// (https://github.com/cx-home/cx-examples/issues/249: 576 MB marked at every
// collection of the [par] phase at 21, where the long-lived tree is 184 MB).
// The baseline is the binding's own: a mark shared with the scrubs under it
// was moved every megabyte by the recursion that built the tree, so the outer
// binding never read a megabyte since it (the first cut of this lever, red on
// its own test). A binding of operators over names and literals — tree's own
// [= $d [- $depth 1]] — is not marked and pays nothing; the tuple's and the
// [?str]'s elements have kid_scrub_after for the same slot (cx-private#2017).
// The answer the binding made is in exec_node's frame, above the scrub.
@[inline]
fn let_base_push() {
	C.cx_let_base_push(scrub_alloc_now())
}

//
// `scalar`: the binding answered a scalar, so nothing it built is held by its
// value. When such a binding allocated let_drop_min_alloc or more, and at least
// half of what the heap holds, what it built and dropped is most of the heap:
// it is collected here, as the binding returns (let_drop_collect), instead of
// when the heap reaches its goal — twice what the collector last marked, i.e.
// with the next binding's values laid out beside the dead ones. binary-trees'
// stretch tree (211 MB at 21) is dropped by a binding that answers a line of
// text; the long-lived tree was then built on top of it up to the 273 MB goal,
// 276.2 MB resident before any [par] worker ran, against Python's 270.4 MB for
// the whole run (https://github.com/cx-home/cx-examples/issues/249, bar: peak
// memory within 5 %). Graded by compiled_let_drop_collect_test.v.
@[noinline]
fn let_scrub(scalar bool) {
	base := C.cx_let_base_pop()
	if base == ~u64(0) {
		return
	}
	alloc := scrub_alloc_now() - base
	if alloc >= kid_scrub_min_alloc {
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			C.cx_stack_scrub(fold_scrub_bytes)
		}
		if scalar && alloc >= let_drop_min_alloc {
			let_drop_collect(alloc)
		}
	}
}

// let_drop_min_alloc — the least a scalar-answering [?let] binding allocated
// for let_drop_collect to weigh it against the heap: under it the pacer's own
// goal is at most a few tens of megabytes over the live set.
const let_drop_min_alloc = u64(32) * 1024 * 1024

// let_drop_collect collects when this thread's binding allocated at least half
// of what the heap holds now (`alloc`: the binding's bytes). The half bounds
// the work: a collection marks at most what is live, and a binding that fires
// allocated at least half the heap's bytes to get here, so the collections this
// adds mark no more than twice what the bindings that ask for them allocated.
@[noinline]
fn let_drop_collect(alloc u64) {
	if alloc >= u64(gc_heap_usage().heap_size) / 2 {
		gc_collect()
	}
}

// walk_let_scrub — a walker [?let] binding's scrub (walk_let_heavy in eval.v),
// once the binding has its value: when this thread allocated a megabyte since
// its last scrub, the dead stack under eval_let's frame is zeroed by the scrub
// that asks which pages are touched every time (cx_stack_scrub). A walker
// recursion goes a little deeper at every level, so the kept scrub's cached
// lowest page (scrub_point's) missed the slots of the pages each level first
// reached: 64 levels each dropping a 1 MiB string kept 28 MB marked
// (https://github.com/cx-home/cx-private/issues/2052, reverse-complement's chunk
// recursion). Not the compiled tree's let_base_push / let_scrub either: its
// baseline is kept for the first 32 open bindings of a thread, and a recursion
// bound by a binding of each level holds one open a level.
// Its threshold stays above scrub_point's due (twice it, a megabyte at the least;
// https://github.com/cx-home/cx-core-code/issues/385 P3c): the two share the mark, and a
// thread whose scrub_point paced to a 1 MiB due (P3a's cap, the issue's bus loop) came due
// for both at the same allocation — walk_let_scrub's asking scrub (a mincore every call)
// then took the crossing in place of scrub_point's kept one. A thread whose scrub_point has
// not paced (64 KB; #2052's walker recursion calls none) keeps the megabyte.
@[noinline]
fn walk_let_scrub() {
	now := scrub_alloc_now()
	mut at := kid_scrub_min_alloc
	due2 := 2 * C.cx_scrub_due()
	if due2 > at {
		at = due2
	}
	if now - C.cx_scrub_mark() >= at {
		C.cx_scrub_mark_set(now)
		C.cx_scrub_cycle_set(gc_cycles())
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			C.cx_stack_scrub(fold_scrub_bytes)
		}
	}
}

// scrub_point — the evaluator's general dead-stack scrub (cx-private#1924
// cut 4b; the fold's own scrub, fold_scrub_after_step, is its first case).
// Called where every frame below the caller is dead — a comprehension's next
// item, a def's call — it zeroes fold_scrub_bytes of that dead stack when
// this thread allocated its due bytes (scrub_point_min_alloc, 64 KB, up to scrub_pace_cap as
// its allocation per collection cycle grows; cx_scrub_pace, cx-core-code#385) since its last scrub,
// or a collection ran since its last scrub and it allocated since (a server's
// handler builds a few KB a request, so its own quarter megabyte comes due
// only every few dozen requests while the collector runs every millisecond or
// two: its dead stack kept naming old requests' values across many
// collections, cx-home/v#62; one scrub per collection keeps a stale slot to
// one collection, and a thread that allocates its quarter megabyte several
// times a collection pays nothing more):
// a loop or a recursion whose step builds a large value (a 1 MB parse) left
// that value named by stale slots of the frames the next step re-enters, so
// the conservative stack scan kept two of them live (a [?for] or a recursive
// def peaked a whole document above the fold). A step that allocates little
// costs two loads and a compare or two.
@[inline]
fn scrub_point() {
	now := scrub_alloc_now()
	mark := C.cx_scrub_mark()
	if now - mark >= C.cx_scrub_due()
		|| (now != mark && gc_cycles() != C.cx_scrub_cycle()) {
		cycles := gc_cycles()
		C.cx_scrub_mark_set(now)
		C.cx_scrub_cycle_set(cycles)
		if cycles != C.cx_scrub_pace_cycle() {
			C.cx_scrub_pace_read(now, cycles, scrub_live_heap(), scrub_point_min_alloc,
				scrub_pace_cap, scrub_pace_shift, scrub_pace_live_shift)
		}
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			C.cx_stack_scrub_kept(fold_scrub_bytes)
		}
	}
}

// call_scrub_point — the scrub at a closure call's entry, from the caller's side
// (invoke_closure_l, https://github.com/cx-home/cx-core-code/issues/469), on marks
// of its own. Due when this thread has allocated since the last scrub here and
// either a dead-stack scrub ran since (cx_scrub_deep: the last call reached deep
// and allocated — a loop's step scrubbed under it) or scrub_point's due of
// allocation has come since (cx_call_scrub_mark). scrub_point's own mark was the
// wrong one: the scrubs a call's body runs deeper set it, so a page call's entry
// was due at 4 of 12 calls (lldb, 6 pages of the def-a-page program), and the
// journal's append-all call, entered after the page's loop scrubbed, at fewer. A
// scrub here clears the flag after it runs, so the entries after it are due
// again only once something scrubs or allocates the due: at most one entry scrub
// a deeper scrub, plus one a due of allocation. It also counts as scrub_point's
// (its mark and cycle).
@[inline]
fn call_scrub_point() {
	now := scrub_alloc_now()
	mark := C.cx_call_scrub_mark()
	if now != mark && (C.cx_scrub_deep() != 0 || now - mark >= C.cx_scrub_due()) {
		C.cx_call_scrub_mark_set(now)
		C.cx_scrub_mark_set(now)
		C.cx_scrub_cycle_set(gc_cycles())
		if C.cx_stack_guard_remaining() > fold_scrub_bytes + eval_stack_margin_bytes {
			C.cx_stack_scrub_kept(fold_scrub_bytes)
			C.cx_scrub_call_note()
		}
		C.cx_scrub_deep_clear()
	}
}
