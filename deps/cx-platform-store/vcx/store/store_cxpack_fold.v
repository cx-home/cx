@[has_globals]
module store

import code
import cxstore
import os
import sync
import sync.stdatomic
import time

// ── #779-class: orphaned-worker quiescence (stream 20 W2) ────────────────────
//
// A background fold worker can outlive its store's FINAL close (close never
// joins it — it must not: close runs under the op-lock the worker needs to
// finish). A same-root REOPEN then builds a FRESH MemStore (new op-lock
// identity) whose open-time discovery/load races the orphaned worker's
// segment renames/removals — the same different-lock-identity class #779
// fixed on the rotation path (observed: store_lazy_load's close→eager-reopen
// failing on a segment the old worker folded away mid-walk). The fix point is
// OPEN: a per-root active-worker registry (its own mutex — never the op-lock,
// so the worker can always finish); opening a root waits until no orphan is
// folding there. Same-root opens that SHARE the live instance (#628) never
// wait — their worker is legitimately theirs.

const g_fold_reg_lock = &sync.Mutex(sync.new_mutex())

__global (
	g_fold_active map[string]int
)

fn fold_reg_enter(root string) {
	mut l := unsafe { g_fold_reg_lock }
	l.@lock()
	g_fold_active[root]++
	l.unlock()
}

fn fold_reg_exit(root string) {
	mut l := unsafe { g_fold_reg_lock }
	l.@lock()
	g_fold_active[root]--
	if g_fold_active[root] <= 0 {
		g_fold_active.delete(root)
	}
	l.unlock()
}

// store_fold_quiesce_root blocks until no fold worker is active on root —
// called by the open path BEFORE building a fresh instance over an existing
// directory. The worker's iterations are bounded (file I/O + µs-scale locked
// bookkeeping), so the wait is short and always terminates.
fn store_fold_quiesce_root(root string) {
	// a job that waits for its store's flusher flushes for itself now
	// (cx-platform-store#60)
	cxstore.sync_hurry_enter()
	defer {
		cxstore.sync_hurry_exit()
	}
	for {
		mut l := unsafe { g_fold_reg_lock }
		l.@lock()
		n := g_fold_active[root]
		l.unlock()
		if n <= 0 {
			return
		}
		time.sleep(time.millisecond)
	}
}

// store_cxpack_fold.v — #617: the #603 size-tiered segment fold, driven OFF
// the flush turn.
//
// The fold is pure amortization work (it merges already-durable segment packs;
// the flush's receipt is complete before any fold starts), but it used to run
// inline inside flush_segment — so at every binary-counter doubling point a
// live publisher's receipt waited on a geometric merge cascade (measured
// 69–720ms at the tail, under the daemon's global sequencer lock: the single
// biggest contributor to the #617 write-back gap).
//
// Here the refs layer drives the backend's fold primitives instead:
//
//   locked store  → a background worker (at most one per store, ms.fold_running)
//                   loops plan → perform → commit; PERFORM (the pack I/O) runs
//                   with NO op-lock held, so publishes flow concurrently and
//                   only the µs-scale plan/commit bookkeeping contends. A
//                   compaction or reload racing the I/O bumps the backend
//                   generation and the commit abandons cleanly.
//   lockless store → folds drain inline (a MemStore without an op-lock is a
//                   single-threaded direct-model store — tests, embedded
//                   fixtures; a worker without a lock would race it). This is
//                   exactly the pre-#617 cascade, byte-for-byte deterministic.
//
// Failure posture: folding is fail-open but LOUD (like the #606 reducer) — a
// fold error never fails the mutation that scheduled it (that data is already
// durable); it logs to stderr and pauses folding until the next flush re-kicks.

// the backlog past which a flush folds inline, and how many pairs it folds
// (cx-platform-store#11). Two pairs per flush removes two segments per one a
// flush adds, so the backlog drains back under the mark.
const pack_fold_inline_backlog = 512
const pack_fold_inline_steps = 2

// the folds a worker plans per lock round (cx-platform-store#11).
const pack_fold_worker_batch = 16

// cx-private#2037 P28X M5 (B) counters (tests): the folds begun, and those
// begun within one heartbeat (flush_interval_ms) of a checkpoint adopt or
// freeze — W2's post-adopt burst stacked the seg-folds on the adopt
__global (
	g_fold_begun     u64
	g_fold_in_window u64
)

// store_fold_quiet_mark — a checkpoint adopt or freeze just ended (caller
// holds the op-lock)
fn store_fold_quiet_mark(mut ms MemStore) {
	stdatomic.store_u64(&ms.fold_quiet_ns, time.sys_mono_now())
}

// store_fold_quiet_left — ns left of the heartbeat after the newest adopt or
// freeze (0 past it, or none yet)
fn store_fold_quiet_left(ms &MemStore) i64 {
	q := stdatomic.load_u64(&ms.fold_quiet_ns)
	if q == 0 {
		return 0
	}
	left := i64(q) + i64(ms.flush_interval_ms) * 1_000_000 - i64(time.sys_mono_now())
	return if left > 0 { left } else { 0 }
}

// store_fold_begin_note — a fold begins now
fn store_fold_begin_note(ms &MemStore) {
	stdatomic.add_u64(&g_fold_begun, 1)
	if store_fold_quiet_left(ms) > 0 {
		stdatomic.add_u64(&g_fold_in_window, 1)
	}
}

// store_cxpack_fold_kick schedules any due segment folds after a flush.
// Caller holds the store op-lock (the flush path always does).
fn store_cxpack_fold_kick(mut ms MemStore) ! {
	if ms.obj_pack == unsafe { nil } {
		return
	}
	// cx-platform-store#11 — BACKPRESSURE. The worker folds one pair per lock
	// round, and a writer flushing back to back (a journal attached to the
	// store flushes three times per landed record) holds the lock most of the
	// time: segments outran the worker, the backlog grew without bound
	// (10 000 records left 18 397 segment files) and every flush that planned
	// over it paid for all of them. Past the high-water mark this flush folds
	// a bounded number of pairs itself, under the lock it already holds, so
	// the backlog cannot grow faster than it is folded; a worker's in-flight
	// plan over a pair folded here abandons at commit (positions gone). Below
	// the mark, a running worker is left to it and nothing is asked of the
	// backend.
	// cx-platform-store#16: the LIVE segment count — segment_count() is the
	// next segment's number, monotonic since the last compaction, so past 512
	// seals in a store's life every flush folded inline on the writer's turn.
	if ms.op_lock != unsafe { nil } && ms.obj_pack.live_segments() > pack_fold_inline_backlog {
		mut sc := cxstore.FoldScratch{}
		for _ in 0 .. pack_fold_inline_steps {
			planned := ms.obj_pack.fold_plan() or { break }
			// the inline driver's temp is its own: a worker may be writing
			// the same pair's temp right now (perform runs unlocked).
			plan := cxstore.FoldPlan{
				...planned
				tmp: planned.tmp + '-inline'
			}
			store_fold_begin_note(ms)
			merged := cxstore.fold_perform_held(plan, mut sc)!
			ms.obj_pack.fold_commit(plan, merged)!
		}
	}
	if ms.op_lock != unsafe { nil } && stdatomic.load_u64(&ms.fold_running) != 0 {
		return
	}
	if !ms.obj_pack.fold_pending() {
		return
	}
	if ms.op_lock == unsafe { nil } {
		return ms.obj_pack.fold_drain()
	}
	stdatomic.store_u64(&ms.fold_running, 1)
	// Registered BEFORE the spawn (under the fold registry's own lock), so a
	// close→reopen sequence can never observe zero activity between the kick
	// and the worker's first instruction.
	fold_reg_enter(ms.root)
	spawn store_cxpack_fold_worker(mut ms)
}

__global (
	// READ (cx-platform-store#226 S3): the last closes that waited for a fold worker, their wait
	// (ns), and the closes that returned with one live because the closing thread still held the
	// op-lock (a nested close; the outer caller's exit joins it)
	g_store_close_fold_joins   = u64(0)
	g_store_close_fold_join_ns = u64(0)
	g_store_close_fold_nested  = u64(0)
	// READ: the folds a worker dropped before its first write because the store had closed
	g_store_fold_cancels = u64(0)
)

// store_close_fold_join — https://github.com/cx-home/cx-platform-store/issues/226 S3 (DESIGN-226
// addendum 1): after the store's last close no writer touches its directory. A fold worker
// (#617) outlives the close's op-lock by design (#779: it needs the lock for its commit), and
// its commit renames the merged segment over the first source and removes the second. The last
// close waits for it here, once the op-lock is let go: a worker past its first write (its merge
// written) commits and exits (one fold: its next plan is cancelled before its first write, see
// store_cxpack_fold_worker); one that has not begun a fold exits at its next check.
fn store_close_fold_join(mut ms MemStore) {
	if ms.is_open || stdatomic.load_u64(&ms.fold_running) == 0 {
		return
	}
	if ms.op_lock != unsafe { nil } && ms.lock_depth > 0 && ms.lock_owner == code.cap_thread_id() {
		g_store_close_fold_nested++
		return
	}
	t0 := time.sys_mono_now()
	// the worker's merged segment may wait for the store's flusher, which the close stopped: a
	// job that waits flushes for itself (as store_fold_quiesce_root)
	cxstore.sync_hurry_enter()
	for stdatomic.load_u64(&ms.fold_running) != 0 {
		time.sleep(100 * time.microsecond)
	}
	cxstore.sync_hurry_exit()
	g_store_close_fold_joins++
	g_store_close_fold_join_ns += time.sys_mono_now() - t0
}

// store_cxpack_fold_worker runs due folds until none remain, then exits
// (cleared fold_running lets the next flush kick a fresh worker). The op-lock
// is held only for plan and commit; the pack read/merge/write I/O in between
// runs unlocked against immutable source segments.
//
// #1411: fold_running is the ONE bit store_stdlib_builtin's single-owner
// refusal reads to tell "the fold worker holds the lock, wait" from "a second
// user thread holds it, refuse CXER1140". It therefore has to be TRUE for the
// whole span in which this worker can hold the lock — so every exit clears it
// AFTER store_lock_exit, never before (the old order left a window between the
// clear and the unlock in which a caller's try_lock failed, read `false`, and
// refused a perfectly single-owner store; cx flow serve's ingress surfaced it
// as an intermittent 400 on a valid webhook delivery, 1 run in 40 under load).
// Both sides go through sync.stdatomic (seq_cst), so the clear cannot become
// visible before the unlock and the reader's load is ordered after its failed
// try_lock.
fn store_cxpack_fold_worker(mut ms MemStore) {
	defer {
		fold_reg_exit(ms.root)
	}
	tr := fab_trace_on()
	// cx-private#2037 P28X M5 (CX_2037_FOLDLEAN=1): the buffers this worker
	// holds across its folds (fold_perform_held)
	mut sc := cxstore.FoldScratch{}
	mut batch := []cxstore.FoldPlan{}
	lean := cxstore.fold_lean_switch()
	mut defer_ms := 0
	mut level := cxstore.Durability.full
	for {
		if batch.len == 0 {
			store_lock_enter(mut ms)
			// https://github.com/cx-home/cx-platform-store/issues/225 S2: a
			// worker that outlived its store's final close plans nothing on
			// the closed store (fold_running cleared after the unlock, #1411)
			if !ms.is_open || ms.obj_pack.is_released() {
				store_lock_exit(mut ms)
				stdatomic.store_u64(&ms.fold_running, 0)
				return
			}
			// cx-platform-store#60: the merged segment's `full` flush waits for
			// the store's flusher to make the device flush
			defer_ms = store_job_defer_ms(ms)
			level = store_take_job_level(mut ms, store_job_kind_fold)
			batch = ms.obj_pack.fold_plans(pack_fold_worker_batch)
			if batch.len == 0 {
				// the size-tier pairing found nothing: the classic rule (any
				// two within a factor of two) still may.
				if p := ms.obj_pack.fold_plan() {
					batch << p
				}
			}
			if batch.len == 0 {
				store_lock_exit(mut ms)
				stdatomic.store_u64(&ms.fold_running, 0)
				return
			}
			store_lock_exit(mut ms)
		}
		plan := batch[0]
		batch.delete(0)
		// https://github.com/cx-home/cx-platform-store/issues/226 S3: a store whose last close
		// has begun gets no new fold: the worker leaves before the plan's first write (its last
		// close waits for it, store_close_fold_join)
		if !ms.is_open || ms.obj_pack.is_released() {
			g_store_fold_cancels++
			stdatomic.store_u64(&ms.fold_running, 0)
			return
		}

		if lean {
			// P28X M5 (B): a fold due within one heartbeat of a checkpoint
			// adopt or freeze waits it out (unlocked) — its allocation does
			// not stack on theirs (W2's post-adopt burst)
			for {
				left := store_fold_quiet_left(ms)
				if left <= 0 {
					break
				}
				time.sleep(time.Duration(left))
			}
		}
		store_fold_begin_note(ms)
		t0 := time.sys_mono_now()
		merged := store_fold_perform(plan, defer_ms, level, mut sc) or {
			// A concurrent compaction/reload deletes source segments AFTER
			// bumping the generation, and a flush's inline fold (the
			// backpressure above, cx-platform-store#11) folds and removes a
			// segment this plan read — distinguish those benign races from a
			// genuine I/O failure by asking whether the plan is still live.
			store_lock_enter(mut ms)
			stale := !ms.obj_pack.fold_plan_live(plan)
			store_lock_exit(mut ms)
			if stale {
				os.rm(plan.tmp) or {}
				continue // the plan's world is gone; re-plan against the new state
			}
			stdatomic.store_u64(&ms.fold_running, 0)
			eprintln('cx store: ${ms.root}: background segment fold failed (folding pauses until the next flush): ${err.msg()}')
			return
		}
		t_io := time.sys_mono_now()

		cxstore.fold_commit_pause_point() // cx-platform-store#225 S2 (tests)
		store_lock_enter(mut ms)
		committed := ms.obj_pack.fold_commit(plan, merged) or {
			store_lock_exit(mut ms)
			stdatomic.store_u64(&ms.fold_running, 0)
			eprintln('cx store: ${ms.root}: segment fold commit failed (folding pauses until the next flush): ${err.msg()}')
			return
		}
		store_lock_exit(mut ms)
		if tr {
			t1 := time.sys_mono_now()
			eprintln('[fab-trace side=store step=seg-fold lo=${plan.lo_idx} hi=${plan.hi_idx} objs=${merged} committed=${committed} io-us=${(t_io - t0) / 1000} commit-us=${(t1 - t_io) / 1000}]')
		}
	}
}

// store_fold_perform — a plan's I/O on the fold worker; at `background` the
// merged segment's `full` flush waits for the store's flusher to make the
// device flush (defer_ms: store_job_defer_ms; cx-platform-store#60).
fn store_fold_perform(plan cxstore.FoldPlan, defer_ms int, level cxstore.Durability, mut sc cxstore.FoldScratch) !int {
	cxstore.sync_defer_begin(defer_ms)
	cxstore.sync_level_begin(level)
	defer {
		cxstore.sync_level_end()
		cxstore.sync_defer_end()
	}
	return cxstore.fold_perform_held(plan, mut sc)
}
