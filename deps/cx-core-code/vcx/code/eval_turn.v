@[has_globals]
module code

import sync

// ── the program's evaluator TURN (RULED: 1411-a) ─────────────────────────────
//
// A CX program is evaluated on ONE thread — until `[$http:serve …]` returns
// without `block` and the program keeps going. From that point the listener's
// executor threads evaluate the handler closure CONCURRENTLY with the main
// thread, over state the evaluator keeps per PROCESS, not per thread: the
// active capability set (`g_active_caps`, narrowed by every `[?with-caps]` and
// by an act's `[effects …]` admission), a Store handle's single-owner
// bookkeeping, the journal's head cache. #1411 measured what that costs: `cx
// flow serve`'s webhook ingress answered `400` to a valid delivery about one
// time in forty under load — once as `CXER0271` (the courier thread was inside
// an act admitted with `[effects [write]]`, so the ingress thread's journal
// append found no `read` grant), and otherwise as `CXER1140` (the ingress
// thread's `try_lock` on the journal's store lost to the tick thread).
//
// The turn is the fix at the seam, not a patch per global: when a serve is
// `serial: true`, the SERVING PROGRAM holds the turn, and a handler runs only
// while it holds the turn too. The main thread takes the turn when it enables
// it and gives it up ONLY inside `[?sleep]` (the one place a courier loop
// blocks by design), so a handler runs during the program's sleep and the
// program's own work is never interleaved with a handler's. There is nothing
// to configure and nothing racy left to reason about: the invariant is
// "one CX evaluation at a time in this process", which is what every program
// had before it called serve.
//
// A program that does NOT ask for `serial` keeps the concurrent engine — the
// http lanes' throughput is untouched, and a handler-only program (the common
// shape: `[block true]`, or a main thread that only waits) never contends.
//
// Ownership is re-entrant per thread (a handler may serve during its own
// `[?sleep]`, and nested acquires from one thread must not self-deadlock).
// `g_eval_turn_owner` is compared only against the CALLER's own thread id, so
// a stale read by another thread can never look like ownership: a releasing
// thread writes owner=0 BEFORE unlocking.

// The mutex is a process constant (the journal registry lock uses the same
// shape): allocated once at startup, so enabling the turn allocates nothing.
const g_eval_turn_mu = &sync.Mutex(sync.new_mutex())

__global (
	g_eval_turn_enabled bool
	g_eval_turn_owner   u64
	g_eval_turn_depth   int
)

// eval_turn_enable switches the turn on for this process and takes it on the
// calling thread. Idempotent: a second serial serve just re-acquires.
pub fn eval_turn_enable() {
	g_eval_turn_enabled = true
	eval_turn_acquire()
}

// eval_turn_enabled answers whether a serial serve has switched the turn on.
pub fn eval_turn_enabled() bool {
	return g_eval_turn_enabled
}

// eval_turn_acquire takes the turn for the calling thread (blocking), or deepens
// it when this thread already holds it. A no-op while the turn is off.
pub fn eval_turn_acquire() {
	if !g_eval_turn_enabled {
		return
	}
	tid := cap_thread_id()
	if g_eval_turn_owner == tid && g_eval_turn_depth > 0 {
		g_eval_turn_depth++
		return
	}
	mut mu := unsafe { g_eval_turn_mu }
	mu.@lock()
	g_eval_turn_owner = tid
	g_eval_turn_depth = 1
}

// eval_turn_release gives one level back; the turn is released to other threads
// when the depth reaches zero. A no-op when this thread does not hold it.
pub fn eval_turn_release() {
	if !g_eval_turn_enabled {
		return
	}
	tid := cap_thread_id()
	if g_eval_turn_owner != tid || g_eval_turn_depth == 0 {
		return
	}
	g_eval_turn_depth--
	if g_eval_turn_depth > 0 {
		return
	}
	g_eval_turn_owner = 0
	mut mu := unsafe { g_eval_turn_mu }
	mu.unlock()
}

// eval_turn_yield gives the turn up entirely around a blocking wait and answers
// the depth to hand back to eval_turn_resume. Answers 0 (and releases nothing)
// when the caller does not hold the turn.
pub fn eval_turn_yield() int {
	if !g_eval_turn_enabled {
		return 0
	}
	tid := cap_thread_id()
	if g_eval_turn_owner != tid || g_eval_turn_depth == 0 {
		return 0
	}
	d := g_eval_turn_depth
	g_eval_turn_depth = 0
	g_eval_turn_owner = 0
	mut mu := unsafe { g_eval_turn_mu }
	mu.unlock()
	return d
}

// eval_turn_resume re-takes the turn at the depth eval_turn_yield answered.
pub fn eval_turn_resume(depth int) {
	if depth == 0 || !g_eval_turn_enabled {
		return
	}
	mut mu := unsafe { g_eval_turn_mu }
	mu.@lock()
	g_eval_turn_owner = cap_thread_id()
	g_eval_turn_depth = depth
}

// eval_turn_held answers whether the calling thread holds the turn (tests).
pub fn eval_turn_held() bool {
	if !g_eval_turn_enabled {
		return false
	}
	return g_eval_turn_owner == cap_thread_id() && g_eval_turn_depth > 0
}
