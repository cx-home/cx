module code

import cx
import time

// ── ProgramState locked accessors ──────────────────────────
//
// Encapsulates the per-field `sync.RwMutex` discipline so directive
// evaluators don't sprinkle inline `.lock()` / `.unlock()` calls. Each
// helper acquires the appropriate lock, performs one minimal map /
// scalar operation, and releases.
//
// A read-modify-write MUST NOT be built by pairing a `*_get` with a
// `*_set`: the gap between them is unlocked, so a concurrent writer's
// update is read stale and then clobbered. Give each RMW its own helper
// that does the whole decision inside ONE critical section — see
// `clock_advance` for the scalar case and the `bh_*` permit helpers
// below for the record case. (#1050 was exactly this: the `[?bulkhead]`
// permit counter was a get/set pair, and it lost both increments and
// decrements under real threads.)
//
// Critically, these helpers do NOT span an `eval_node` body. POSIX
// rwlocks are non-recursive: holding `cb_state_lock` and recursing
// into another `[?circuit-breaker]` would deadlock. The pattern at
// `eval_circuit_breaker` / `eval_bulkhead` / `eval_rate_limit` is:
//
//   1. Acquire write lock, snapshot rec, apply pre-body update,
//      write back, release.
//   2. Call `eval_node(body, env)` unlocked.
//   3. Acquire write lock, re-read latest rec, apply post-body
//      update, write back, release.
//
// The split-RMW pattern leaves a small re-read window during the
// body eval. Concurrent workers at the SAME source-text key may see
// each other's pre-body updates; that's the §10.2.7 state-identity
// contract working as designed.

// ── cb_state (circuit-breaker) ──────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) cb_get(key string) ?CbStateRecord {
	s.cb_state_lock.rlock()
	defer { s.cb_state_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.cb_state {
		r := unsafe { s.cb_state[key] }
		return r
	}
	return none
}

@[inline]
fn (mut s ProgramState) cb_set(key string, r CbStateRecord) {
	s.cb_state_lock.lock()
	defer { s.cb_state_lock.unlock() }
	s.cb_state[key] = r
}

// ── rate_state (rate-limit) ─────────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) rate_get(key string) ?RateStateRecord {
	s.rate_state_lock.rlock()
	defer { s.rate_state_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.rate_state {
		r := unsafe { s.rate_state[key] }
		return r
	}
	return none
}

@[inline]
fn (mut s ProgramState) rate_set(key string, r RateStateRecord) {
	s.rate_state_lock.lock()
	defer { s.rate_state_lock.unlock() }
	s.rate_state[key] = r
}

// ── bulkhead_state ──────────────────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) bh_get(key string) BulkheadStateRecord {
	s.bulkhead_state_lock.rlock()
	defer { s.bulkhead_state_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.bulkhead_state {
		r := unsafe { s.bulkhead_state[key] }
		return r
	}
	return BulkheadStateRecord{}
}

@[inline]
fn (mut s ProgramState) bh_set(key string, r BulkheadStateRecord) {
	s.bulkhead_state_lock.lock()
	defer { s.bulkhead_state_lock.unlock() }
	s.bulkhead_state[key] = r
}

// ── bulkhead permit path (#1050) ────────────────────────────────────────────
//
// The permit counter is a read-modify-write — "is a slot free? then take
// it" on entry, "give it back" on exit. Split across `bh_get` … `bh_set`
// it was NOT atomic: two arrivals could read the same `in_flight`, both
// admit over capacity, and the later `bh_set` clobber the earlier's
// increment. The same split lost DECREMENTS on release, so `in_flight`
// only ever drifted upward and every later arrival shed CXER0152 while
// the bulkhead sat under capacity. Wrong in both directions, permanently.
//
// The helpers below each perform one whole decision inside a SINGLE
// write-lock critical section — the shape `clock_advance` already uses
// for the mock clock. They are the only supported way to move a permit;
// `bh_get`/`bh_set` remain for the config/inspection paths that do not
// touch the counter.

// bh_try_acquire records the directive's configured caps and takes a slot
// if one is free, atomically. Returns true when the caller owns a permit,
// which it MUST pair with exactly one `bh_release`.
fn (mut s ProgramState) bh_try_acquire(key string, max_n i64, queue_n i64) bool {
	s.bulkhead_state_lock.lock()
	defer { s.bulkhead_state_lock.unlock() }
	mut r := BulkheadStateRecord{}
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.bulkhead_state {
		existing := unsafe { s.bulkhead_state[key] }
		r = existing
	}
	// Record max + queue cap so the cooperative scheduler's settle phase
	// (scheduler.v `settle`) can detect "slot freed → wake first queued
	// waiter" without reaching back into the originating directive's AST.
	// Recorded on EVERY arrival, admitted or shed, as before the fix.
	r.max_concurrent = int(max_n)
	r.queue_cap = int(queue_n)
	mut took := false
	if i64(r.in_flight) < max_n {
		r.in_flight++
		took = true
	}
	s.bulkhead_state[key] = r
	return took
}

// bh_try_enqueue parks `tid` on the FIFO wait queue when the queue has
// room, atomically. Returns true when the caller is queued — the
// scheduler will convert that entry into an in-flight slot via
// `bh_grant_next`, so a true return also owes exactly one `bh_release`.
fn (mut s ProgramState) bh_try_enqueue(key string, queue_n i64, tid int) bool {
	s.bulkhead_state_lock.lock()
	defer { s.bulkhead_state_lock.unlock() }
	mut r := BulkheadStateRecord{}
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.bulkhead_state {
		existing := unsafe { s.bulkhead_state[key] }
		r = existing
	}
	if i64(r.queued) >= queue_n {
		return false
	}
	r.queued++
	r.wait_queue << tid
	s.bulkhead_state[key] = r
	return true
}

// bh_release returns one in-flight slot, atomically. Exactly one call per
// successful `bh_try_acquire` / granted `bh_try_enqueue`.
fn (mut s ProgramState) bh_release(key string) {
	s.bulkhead_state_lock.lock()
	defer { s.bulkhead_state_lock.unlock() }
	mut r := BulkheadStateRecord{}
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.bulkhead_state {
		existing := unsafe { s.bulkhead_state[key] }
		r = existing
	}
	r.in_flight--
	s.bulkhead_state[key] = r
}

// bh_grant_next pops the wait-queue head and converts it into an
// in-flight slot, atomically — the scheduler's half of the permit
// handshake. Returns the granted task id, or none when no slot is free
// or nobody is waiting.
fn (mut s ProgramState) bh_grant_next(key string) ?int {
	s.bulkhead_state_lock.lock()
	defer { s.bulkhead_state_lock.unlock() }
	mut r := BulkheadStateRecord{}
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.bulkhead_state {
		existing := unsafe { s.bulkhead_state[key] }
		r = existing
	} else {
		return none
	}
	if r.in_flight >= r.max_concurrent || r.wait_queue.len == 0 {
		return none
	}
	granted := r.wait_queue[0]
	r.wait_queue.delete(0)
	r.queued--
	r.in_flight++
	s.bulkhead_state[key] = r
	return granted
}

// bh_snapshot_all returns a copy of every (key, record) pair under
// the read lock. Used by the scheduler's bulkhead-queue settle pass
// (vcx/code/scheduler.v) so the iteration doesn't race with worker
// `bh_set` calls from spawned `:par` tasks.
fn (mut s ProgramState) bh_snapshot_all() map[string]BulkheadStateRecord {
	s.bulkhead_state_lock.rlock()
	defer { s.bulkhead_state_lock.runlock() }
	mut out := map[string]BulkheadStateRecord{}
	for k, v in s.bulkhead_state {
		out[k] = v
	}
	return out
}

// ── channels ────────────────────────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) channel_get(name string) ?&ChannelRecord {
	s.channels_lock.rlock()
	defer { s.channels_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if name in s.channels {
		c := unsafe { s.channels[name] }
		return c
	}
	return none
}

@[inline]
fn (mut s ProgramState) channel_set(name string, c &ChannelRecord) {
	s.channels_lock.lock()
	defer { s.channels_lock.unlock() }
	s.channels[name] = c
}

// channel_declare files a freshly declared channel under a key no live
// channel holds and answers it (cx-core-code#121; code.md §10.4.1: every
// [?channel] evaluation declares its own stream). The first declaration of
// NAME is keyed NAME (the handle prints as before); a later one while NAME
// is live is keyed NAME#k, k the declaration count. One critical section, so
// two workers declaring one name concurrently get two keys.
fn (mut s ProgramState) channel_declare(name string, rec &ChannelRecord) string {
	s.channels_lock.lock()
	defer { s.channels_lock.unlock() }
	mut key := name
	if name in s.channels {
		mut n := s.channel_decls[name] or { 1 }
		for {
			n++
			key = '${name}#${n}'
			if key !in s.channels {
				break
			}
		}
		s.channel_decls[name] = n
	}
	mut r := unsafe { rec }
	r.name = key
	s.channels[key] = rec
	return key
}

@[inline]
fn (mut s ProgramState) channel_has(name string) bool {
	s.channels_lock.rlock()
	defer { s.channels_lock.runlock() }
	return name in s.channels
}

// ── workers ─────────────────────────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) worker_get(name string) ?&WorkerRecord {
	s.workers_lock.rlock()
	defer { s.workers_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if name in s.workers {
		w := unsafe { s.workers[name] }
		return w
	}
	return none
}

@[inline]
fn (mut s ProgramState) worker_set(name string, w &WorkerRecord) {
	s.workers_lock.lock()
	defer { s.workers_lock.unlock() }
	s.workers[name] = w
}

@[inline]
fn (mut s ProgramState) worker_has(name string) bool {
	s.workers_lock.rlock()
	defer { s.workers_lock.runlock() }
	return name in s.workers
}

// ── worker lifecycle (concurrent [?worker] ↔ [?cancel] arbitration) ──────────
//
// The cancel request ([?cancel], main thread) and the terminal publish
// (run_worker_thread, worker thread) both check-then-write the record's
// done/cancelled/result fields. Without a shared critical section the two
// interleave: a body completing between [?cancel]'s done-check and its stamp
// clobbered the WORKER_CANCELLED chain with the body's value — the
// program-conc-017 "[ok] instead of CXER0221/CXER0260" flake. All three
// transitions below take workers_lock so exactly one terminal outcome wins,
// per §10.5.4: cancel-while-running wins over a later body completion; a
// body that completed FIRST keeps its value (cancel of a done worker is a
// no-op).

// worker_request_cancel implements the §10.5.4 request semantics: a
// still-running worker is marked cancelled with the WORKER_CANCELLED /
// CANCELLED chain stamped as its terminal result; a worker that already
// ran to completion keeps its value. `result` is written BEFORE the
// `cancelled` flag flips so the [?wait-for] spin (which exits on the flag,
// unlocked) always reads a complete record.
fn (mut s ProgramState) worker_request_cancel(rec_ptr &WorkerRecord) {
	mut rec := unsafe { rec_ptr }
	s.workers_lock.lock()
	if rec.done {
		s.workers_lock.unlock()
		return
	}
	rec.result = mk_err_with_slots('cx-err:CXER0221', [
		Slot{ label: 'cause', value: mk_err_with_slots('cx-err:CXER0260', []) },
	])
	rec.cancelled = true
	s.workers_lock.unlock()
	// a worker parked in a channel wait sleeps until a post (chan_park_cap):
	// wake it to observe the cancel (cx-core-code#116)
	chan_post_worker_waits(mut s, rec)
}

// worker_publish stores a concurrent worker's terminal result. A record
// already stamped cancelled keeps the WORKER_CANCELLED chain (the cancel
// request won the §10.5.4 arbitration); `done` flips last either way.
fn (mut s ProgramState) worker_publish(rec_ptr &WorkerRecord, result cx.Node) {
	mut rec := unsafe { rec_ptr }
	s.workers_lock.lock()
	defer { s.workers_lock.unlock() }
	if !rec.cancelled {
		rec.result = result
	}
	rec.done = true
	chan_parker_drop(voidptr(&rec.chan_parker))
}

// worker_publish_cancelled marks the terminal state of a worker whose BODY
// observed cancellation at a cancellation point (CXER0260 surfaced from
// [?send]/[?receive]/[?check-cancel]/[?sleep]/[?for], §10.5.4) — the worker
// terminated via [?cancel], so the terminal shape is the same
// WORKER_CANCELLED chain the cancel-side stamp writes. When the cancel
// request already stamped the record, that stamp IS the result
// (cx-core-code#96): it names the [?cancel] that ended the worker, and the
// worker thread's own chain — built after its body unwound, when its position
// slot is back at the [?worker] form — replaced it whenever [?wait-for] read
// the record late (program-conc-016 answered at= the worker form under load).
// Only a cancellation nobody stamped (a body that raised CXER0260 itself)
// writes the chain here.
fn (mut s ProgramState) worker_publish_cancelled(rec_ptr &WorkerRecord) {
	mut rec := unsafe { rec_ptr }
	s.workers_lock.lock()
	defer { s.workers_lock.unlock() }
	if !rec.cancelled {
		rec.result = mk_err_with_slots('cx-err:CXER0221', [
			Slot{ label: 'cause', value: mk_err_with_slots('cx-err:CXER0260', []) },
		])
	}
	rec.cancelled = true
	rec.done = true
	chan_parker_drop(voidptr(&rec.chan_parker))
}

// ── services ────────────────────────────────────────────────────────────────

@[inline]
pub fn (mut s ProgramState) service_get(name string) ?&ServiceRecord {
	s.services_lock.rlock()
	defer { s.services_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if name in s.services {
		r := unsafe { s.services[name] }
		return r
	}
	return none
}

@[inline]
pub fn (mut s ProgramState) service_set(name string, r &ServiceRecord) {
	s.services_lock.lock()
	defer { s.services_lock.unlock() }
	s.services[name] = r
}

@[inline]
pub fn (mut s ProgramState) service_has(name string) bool {
	s.services_lock.rlock()
	defer { s.services_lock.runlock() }
	return name in s.services
}

// service_next_port atomically increments and returns the previous
// next_service_port value (the assigned port).
pub fn (mut s ProgramState) service_next_port() int {
	s.services_lock.lock()
	defer { s.services_lock.unlock() }
	port := s.next_service_port
	s.next_service_port++
	return port
}

// ── futures ─────────────────────────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) future_get(id string) ?&FutureRecord {
	s.futures_lock.rlock()
	defer { s.futures_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if id in s.futures {
		f := unsafe { s.futures[id] }
		return f
	}
	return none
}

@[inline]
fn (mut s ProgramState) future_set(id string, f &FutureRecord) {
	s.futures_lock.lock()
	defer { s.futures_lock.unlock() }
	s.futures[id] = f
}

// future_alloc_id atomically returns the next future id and bumps
// the counter. Used by `eval_async` to mint unique handles.
fn (mut s ProgramState) future_alloc_id() string {
	s.futures_lock.lock()
	defer { s.futures_lock.unlock() }
	id := 'f-${s.next_future_id}'
	s.next_future_id++
	return id
}

// FutureOutcome is a future's state, value and cause as one read saw them.
struct FutureOutcome {
	state string
	value cx.Node
	cause cx.Node
}

// future_outcome reads a future's state, value and cause in one hold of the
// futures lock future_publish writes them under (cx-core-code#229). Read
// without it, an awaiter on another core could see the terminal state before
// the value: the record's initial empty node answered a future's value
// (`((), 4)` for `[?await-all [?for [in $i (1, 2)] [yield [?async [* $i 2]]]]]`),
// or a torn node, the new kind over the old payload, read an address as an int.
fn (mut s ProgramState) future_outcome(f &FutureRecord) FutureOutcome {
	s.futures_lock.rlock()
	defer { s.futures_lock.runlock() }
	return FutureOutcome{
		state: f.state
		value: f.value
		cause: f.cause
	}
}

fn future_terminal(state string) bool {
	return state in ['done', 'failed', 'cancelled']
}

// future_publish stamps a concurrent future's terminal state under the
// futures lock (#541) — one locked transition, mirroring worker_publish's
// arbitration: an already-terminal future is never re-stamped (completion
// and cancellation cannot interleave into a torn state; for a body with no
// cancellation point, completion wins — §10.5.1 terminal states never
// change).
fn (mut s ProgramState) future_publish(mut f FutureRecord, state string, value cx.Node, cause cx.Node) {
	s.futures_lock.lock()
	defer { s.futures_lock.unlock() }
	if f.state in ['done', 'failed', 'cancelled'] {
		return
	}
	f.state = state
	f.value = value
	f.cause = cause
	f.parked_until_ns = 0
}

// futures_parked_earliest reports the concurrent-future park picture for
// the await barriers (#541): (runnable, earliest) where `runnable` counts
// spawned futures that are non-terminal AND not parked at a mock sleep,
// and `earliest` is the soonest parked wake time (0 when none parked).
// The barrier may advance the logical clock ONLY when runnable == 0 —
// otherwise a real-time body still making progress would race the clock.
//
// #1499 — A FUTURE WHOSE CANCELLATION HAS BEEN REQUESTED IS INVISIBLE HERE.
// It is neither runnable nor a sleeper the barrier may move time for: it is
// waiting to OBSERVE a cancellation, and the only thing that can end its park
// is the flag it already carries. Advancing the clock to its wake is the
// barrier answering a question nobody asked, and it is what made
// `program-async-011-await-race-cancels-losers` flake.
//
// The mechanism, measured on `80274d84d` (a head whose whole diff was two
// stale comment lines, under a 15-minute load average of 37-56):
// `[?await-race]` resolves `fast` and requests cancellation on `$slow`, which
// is parked at `[?sleep 10s mock]` in a loop that checks `cancel_requested`
// first and `clock_now() >= wake` second. The following `[?await $slow]`
// barrier saw `runnable == 0`, took `$slow`'s own wake as `earliest`, and
// advanced the clock straight to it — so the parked loop's next poll could
// find time already past its wake and return `ok` before it ever saw the flag.
// `$slow` completed and the case read `(fast, slow)` instead of the
// cancellation it pins. Neither the sleep's duration nor the load is the root:
// the barrier was moving time on behalf of a future it had been told to stop.
//
// Narrow on purpose. A cancelled sleeper does not hide ANOTHER future's wake
// (the row for that is in futures_parked_cancel_test.v), so one cancellation
// can never stall the battery; and not counting it runnable matters just as
// much, because a barrier waiting for quiescence would otherwise never get it.
fn (mut s ProgramState) futures_parked_earliest() (int, i64) {
	s.futures_lock.rlock()
	defer { s.futures_lock.runlock() }
	mut runnable := 0
	mut earliest := i64(0)
	for _, f in s.futures {
		if !f.concurrent {
			continue
		}
		if f.state in ['done', 'failed', 'cancelled'] {
			continue
		}
		if f.cancel_requested {
			continue
		}
		p := f.parked_until_ns
		if p == 0 {
			runnable++
		} else if earliest == 0 || p < earliest {
			earliest = p
		}
	}
	return runnable, earliest
}

// futures_woken_by answers the spawned futures a move of the logical clock
// to `now` wakes: concurrent, non-terminal, not told to stop, and parked at a
// mock sleep whose wake is at or before `now` (cx-core-code#294). Asked
// BEFORE the move, so a future that sees the moved clock at once is named too.
fn (mut s ProgramState) futures_woken_by(now i64) []&FutureRecord {
	s.futures_lock.rlock()
	defer { s.futures_lock.runlock() }
	mut out := []&FutureRecord{}
	for _, f in s.futures {
		if !f.concurrent || f.cancel_requested || f.state in ['done', 'failed', 'cancelled'] {
			continue
		}
		p := f.parked_until_ns
		if p > 0 && p <= now {
			out << f
		}
	}
	return out
}

// futures_settled answers whether every future in `fs` has run since the
// clock moved to `now`: it is terminal, told to stop, parked again at a wake
// past `now`, or asleep in a blocked channel op (cx-core-code#294). A future
// still parked at a wake at or before `now` has not yet seen the move.
fn (mut s ProgramState) futures_settled(fs []&FutureRecord, now i64) bool {
	s.futures_lock.rlock()
	defer { s.futures_lock.runlock() }
	for f in fs {
		if f.state in ['done', 'failed', 'cancelled'] || f.cancel_requested || f.chan_waiting {
			continue
		}
		if f.parked_until_ns > now {
			continue
		}
		return false
	}
	return true
}

// ── test_counters / test_err_counts / test_seq_idx ──────────────────────────

@[inline]
fn (mut s ProgramState) test_counter_get(key string) i64 {
	s.test_counters_lock.rlock()
	defer { s.test_counters_lock.runlock() }
	return s.test_counters[key] or { i64(0) }
}

@[inline]
fn (mut s ProgramState) test_counter_set(key string, v i64) {
	s.test_counters_lock.lock()
	defer { s.test_counters_lock.unlock() }
	s.test_counters[key] = v
}

@[inline]
fn (mut s ProgramState) test_err_count_get(key string) i64 {
	s.test_err_counts_lock.rlock()
	defer { s.test_err_counts_lock.runlock() }
	return s.test_err_counts[key] or { i64(0) }
}

@[inline]
fn (mut s ProgramState) test_err_count_set(key string, v i64) {
	s.test_err_counts_lock.lock()
	defer { s.test_err_counts_lock.unlock() }
	s.test_err_counts[key] = v
}

@[inline]
fn (mut s ProgramState) test_seq_idx_get(key string) int {
	s.test_seq_idx_lock.rlock()
	defer { s.test_seq_idx_lock.runlock() }
	return s.test_seq_idx[key] or { 0 }
}

@[inline]
fn (mut s ProgramState) test_seq_idx_set(key string, v int) {
	s.test_seq_idx_lock.lock()
	defer { s.test_seq_idx_lock.unlock() }
	s.test_seq_idx[key] = v
}

// ── scheduler_tasks ─────────────────────────────────────────────────────────

@[inline]
fn (mut s ProgramState) scheduler_task_get(id int) ?&TaskRecord {
	s.scheduler_tasks_lock.rlock()
	defer { s.scheduler_tasks_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if id in s.scheduler_tasks {
		t := unsafe { s.scheduler_tasks[id] }
		return t
	}
	return none
}

@[inline]
fn (mut s ProgramState) scheduler_task_has(id int) bool {
	s.scheduler_tasks_lock.rlock()
	defer { s.scheduler_tasks_lock.runlock() }
	return id in s.scheduler_tasks
}

@[inline]
fn (mut s ProgramState) scheduler_task_set(id int, t &TaskRecord) {
	s.scheduler_tasks_lock.lock()
	defer { s.scheduler_tasks_lock.unlock() }
	s.scheduler_tasks[id] = t
}

@[inline]
fn (mut s ProgramState) scheduler_task_delete(id int) {
	s.scheduler_tasks_lock.lock()
	defer { s.scheduler_tasks_lock.unlock() }
	s.scheduler_tasks.delete(id)
}

// ── clock_lock group (now_ns / await_deadline_ns / current_future_id
//                     / current_task_id) ─────────────────────────────────────

@[inline]
fn (mut s ProgramState) clock_now() i64 {
	s.clock_lock.rlock()
	defer { s.clock_lock.runlock() }
	return s.now_ns
}

@[inline]
fn (mut s ProgramState) clock_advance(ns i64) i64 {
	s.clock_lock.lock()
	defer { s.clock_lock.unlock() }
	s.now_ns += ns
	return s.now_ns
}

@[inline]
fn (mut s ProgramState) clock_set(ns i64) {
	s.clock_lock.lock()
	defer { s.clock_lock.unlock() }
	s.now_ns = ns
}

@[inline]
fn (mut s ProgramState) await_deadline_get() i64 {
	s.clock_lock.rlock()
	defer { s.clock_lock.runlock() }
	return s.await_deadline_ns
}

@[inline]
fn (mut s ProgramState) await_deadline_set(v i64) {
	s.clock_lock.lock()
	defer { s.clock_lock.unlock() }
	s.await_deadline_ns = v
}

@[inline]
fn (mut s ProgramState) current_future_get() string {
	s.clock_lock.rlock()
	defer { s.clock_lock.runlock() }
	return s.current_future_id
}

@[inline]
fn (mut s ProgramState) current_future_set(v string) {
	s.clock_lock.lock()
	defer { s.clock_lock.unlock() }
	s.current_future_id = v
}

@[inline]
fn (mut s ProgramState) current_task_get() int {
	s.clock_lock.rlock()
	defer { s.clock_lock.runlock() }
	return s.current_task_id
}

@[inline]
fn (mut s ProgramState) current_task_set(v int) {
	s.clock_lock.lock()
	defer { s.clock_lock.unlock() }
	s.current_task_id = v
}

// drain_workers_at_exit is EV-WORKER-EXIT (code.md §14.4, stream 22
// W4 — the one register row RULED AGAINST shipped behavior, L76):
// cancel-and-drain at top-level return. Every non-terminal worker
// receives the cancellation stamp (a body parked at a §10.5.4
// cancellation point observes it and terminates CANCELLED; a body
// with no cancellation point runs to completion — cancellation is
// cooperative, so its effects land and it is never orphaned), then
// the runtime JOINS each to quiescence. Exit is deterministic: no
// worker outlives the program. A non-cancellable infinite body hangs
// exit by construction — inherent to cooperative cancellation, and
// exactly the visibility the rule wants (never a silent kill).
pub fn (mut s ProgramState) drain_workers_at_exit() {
	// REPEATED passes, not one shot: a single snapshot+cancel+join RACES
	// spawns that happen DURING the drain — a supervisor worker reacting
	// to a cancelled child by RESTARTING it mints a fresh record after the
	// snapshot, and that newborn is never stamped, parks at its (checked!)
	// cancellation point with cancelled=false, and outlives the program.
	// Measured 2026-08-23 (supervise sup-012, cli profile, full-parallel
	// suite): main sat in this join for 3.5 hours while a post-snapshot
	// supervise worker spun in channel_sub_receive_single — whose
	// worker_cancel_pending check was live the whole time — because no
	// pass ever cancelled it. Each pass joins its own snapshot fully;
	// the next pass catches anything born meanwhile; quiescence = an
	// empty snapshot. Restart chains terminate because the SPAWNING
	// worker is itself stamped in the following pass and observes it at
	// its next cancellation point.
	for {
		s.workers_lock.lock()
		mut live := []&WorkerRecord{}
		for _, rec in s.workers {
			if !rec.done {
				live << rec
			}
		}
		s.workers_lock.unlock()
		if live.len == 0 {
			return
		}
		for rec in live {
			s.worker_request_cancel(rec)
		}
		for rec in live {
			for !rec.done {
				time.sleep(time.millisecond)
			}
		}
	}
}

// drain_futures_at_exit is the OTHER half of the §10.5.1 spawn contract —
// "a spawned body that is never awaited still runs to a terminal state
// BEFORE TOP-LEVEL PROGRAM RETURN", the clause that makes
// `[?async [ship $order]]` with no await ship the order.
//
// It was not implemented. An un-awaited future was simply abandoned when
// the top level returned, so a fire-and-forget body outlived by the
// program's own return never ran to completion: a spawn whose body slept
// 800 ms returned in 106 ms with the body dropped. Eagerness was fine —
// the body STARTS without an await (#541) — but starting is not the
// guarantee; completing is (found working #814).
//
// This JOINS, it does not cancel, and that is the difference from
// drain_workers_at_exit above. EV-WORKER-EXIT rules `[?worker]` bodies
// cancel-and-drained, so a worker parked at a §10.5.4 point terminates
// CANCELLED. §10.5.1 makes the stronger promise for futures: the body runs
// to a terminal state, subject only to a cancellation someone explicitly
// requested. Cancelling here would break exactly the case the spec names —
// the order would not ship.
//
// The mock-clock arm mirrors the await barrier (async.v await_concurrent):
// an un-awaited body parked at `[?sleep DUR mock]` is waiting on LOGICAL
// time, which only a barrier moves. With no awaiter left to move it, this
// drain is the barrier — when nothing is runnable and something is parked,
// advance to the earliest wake. Without that arm a fire-and-forget mock
// sleep would hang exit forever, since real time never reaches a logical
// deadline.
//
// A fire-and-forget body that blocks forever on something real hangs exit
// by construction. That is the same visibility EV-WORKER-EXIT accepts, and
// it is preferable to the silent drop it replaces.
pub fn (mut s ProgramState) drain_futures_at_exit() {
	for {
		s.futures_lock.rlock()
		mut live := 0
		for _, f in s.futures {
			if !f.concurrent {
				continue // the lazy drive-at-await substrate has nothing running
			}
			if f.state in ['done', 'failed', 'cancelled'] {
				continue
			}
			live++
		}
		s.futures_lock.runlock()
		if live == 0 {
			return
		}
		runnable, earliest := s.futures_parked_earliest()
		if runnable == 0 && earliest > 0 {
			now := s.clock_now()
			if earliest > now {
				s.clock_advance(earliest - now)
			}
		}
		time.sleep(time.millisecond)
	}
}

// ── closeables (the [?with-open] close-contract registry) ───────────────────
//
// #1219 — `closeables` had a lock since the registry was built and NOTHING
// took it: every producer inserted with `state.closeables[id] = …` and
// fire_close read with `state.closeables[id] or { return }`, from whichever
// thread happened to be running. The supervisor loop is a [?worker], so it
// registers monitors and fires closes on ITS thread while the program thread
// subscribes to the event stream and, at stop, probes liveness through another
// monitor. Two threads inserting into and reading one V map is memory
// corruption, and it reproduced as rc=139 in `fire_close` at the dereference
// of the slot pointer `map_get_check` returned — 2 in 1,600 runs of the
// supervise panic-restart fixtures, the exact stack the profile gate recorded
// twice. The [bin] lane's `[?close]` fired from a [?match] arm in the loop
// closure is that path.
//
// Same discipline as every registry above: one minimal operation per critical
// section, never spanning a `close_fn()` call (a close may register or close
// other handles — supervise's stop does — and the rwlock is non-recursive).

// closeable_register mints the next close-id under the lock and files the
// record against it. The id is what the producer stamps on the handle.
pub fn (mut s ProgramState) closeable_register(rec &CloseableRecord) string {
	s.closeables_lock.lock()
	defer { s.closeables_lock.unlock() }
	id := '${s.next_close_id}'
	s.next_close_id++
	s.closeables[id] = rec
	return id
}

// closeable_register_as files a record under a caller-chosen id — the
// concurrency handles use `worker:<name>` / `future:<id>` so a close on the
// handle finds the task without a second registry.
fn (mut s ProgramState) closeable_register_as(id string, rec &CloseableRecord) {
	s.closeables_lock.lock()
	defer { s.closeables_lock.unlock() }
	s.closeables[id] = rec
}

@[inline]
fn (mut s ProgramState) closeable_has(id string) bool {
	s.closeables_lock.rlock()
	defer { s.closeables_lock.runlock() }
	return id in s.closeables
}

// closeable_claim is the idempotence point of fire_close: it returns the
// record iff THIS caller is the one that closes it, flipping `closed` inside
// the same critical section. A second close — from the same thread or another
// — gets none and is the silent no-op the contract promises. Doing the
// check-then-set here rather than in fire_close is what makes "exactly once"
// true across threads and not just within one.
fn (mut s ProgramState) closeable_claim(id string) ?&CloseableRecord {
	s.closeables_lock.lock()
	defer { s.closeables_lock.unlock() }
	mut rec := s.closeables[id] or { return none }
	if rec.closed {
		return none
	}
	rec.closed = true
	return rec
}

// closeable_forget drops a record whose handle can no longer be closed — a
// retired timer (cx-core-code#61). A later close of that id finds nothing and
// is the no-op closeable_claim already makes of an unknown id.
fn (mut s ProgramState) closeable_forget(id string) {
	s.closeables_lock.lock()
	defer { s.closeables_lock.unlock() }
	s.closeables.delete(id)
}

// close_log_append records a fired close for [?test-close-log]. An array
// append from two threads is a realloc race; it rides the registry's lock.
fn (mut s ProgramState) close_log_append(label string) {
	s.closeables_lock.lock()
	defer { s.closeables_lock.unlock() }
	s.close_log << label
}

fn (mut s ProgramState) close_log_joined() string {
	s.closeables_lock.rlock()
	defer { s.closeables_lock.runlock() }
	return s.close_log.join(',')
}

// ── monitors ([?monitor] delivery cursors) ──────────────────────────────────
//
// #1219, the same defect one registry over: `monitor_pos` is written by
// [?monitor] (open), by every monitor receive (cursor advance) and by the
// monitor's close_fn (delete), and the supervisor loop worker and the program
// thread both do all three.

// monitor_open mints a monitor id for `wname`, opens its cursor at 0 and
// returns (key, id). The key format is the one every monitor helper reads.
fn (mut s ProgramState) monitor_open(wname string) (string, int) {
	s.monitors_lock.lock()
	defer { s.monitors_lock.unlock() }
	s.next_monitor++
	mid := s.next_monitor
	key := wname + '\x00' + mid.str()
	s.monitor_pos[key] = 0
	return key, mid
}

@[inline]
fn (mut s ProgramState) monitor_pos_get(key string) ?int {
	s.monitors_lock.rlock()
	defer { s.monitors_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.monitor_pos {
		p := unsafe { s.monitor_pos[key] }
		return p
	}
	return none
}

@[inline]
fn (mut s ProgramState) monitor_pos_set(key string, pos int) {
	s.monitors_lock.lock()
	defer { s.monitors_lock.unlock() }
	s.monitor_pos[key] = pos
}

@[inline]
fn (mut s ProgramState) monitor_pos_delete(key string) {
	s.monitors_lock.lock()
	defer { s.monitors_lock.unlock() }
	s.monitor_pos.delete(key)
}

// ── source: #1229 — the rest of the registry class ─────────────────────────
//
// The #1219 class audit (ledger/rulings_2026_09_03_zero_kind_1219.md Q1,
// RULED 1a). Every ProgramState map an evaluator path writes is written from
// whichever thread runs that path, and [?worker] / [?async] bodies run on
// their own threads. Each registry below went red under a seven-thread
// hammer on the unlocked binary before it got its lock — the rates are in
// vcx/tests/async_conc_umbrella_test.v (the `#1229` section), which pins
// every hammer but module_table's — that one also grew the root Scope from
// the worker threads, which is not a ProgramState registry but the seventh
// writer of the class: the Scope is copied at spawn (scope_copy_for_spawn,
// eval.v, #1230) and the hammer is pinned in the umbrella's `#1230` section.
// Same discipline as above: one lock per registry, one
// minimal operation per critical section, the id minted in the same
// section as the insert, never spanning eval_node (rwlocks do not nest).

// ── slice_literals (first-class Slice values, `__cx_slice__`) ───────────────
//
// Unlocked, two threads minting `slice-N` at once handed both the same id
// and the later insert's axes to the earlier's reader — "slice index must
// be an integer" and V `array.get` index-out-of-range panics through a
// corrupted axes array, 10 of 10 hammer runs.

fn (mut s ProgramState) slice_register(axes []cx.SliceAxis) string {
	s.slice_literals_lock.lock()
	defer { s.slice_literals_lock.unlock() }
	id := 'slice-${s.next_slice_id}'
	s.next_slice_id++
	s.slice_literals[id] = axes
	return id
}

fn (mut s ProgramState) slice_axes(id string) ?[]cx.SliceAxis {
	s.slice_literals_lock.rlock()
	defer { s.slice_literals_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if id in s.slice_literals {
		a := unsafe { s.slice_literals[id] }
		return a
	}
	return none
}

// ── iter_closures (EV-PULL parked transforms) ───────────────────────────────
//
// Unlocked: SIGSEGV in invoke_partial_l / invoke_positional_l (a Closure
// read through a corrupted entry), "[?map] [using …] must evaluate to a
// CALLABLE value" for a closure that was one, and swapped transforms (an
// id collision) — 10 of 10 runs.

// iter_closure_park answers the heap entry the new iterator owns
// (IteratorNode.host, cx-private#1895) — nothing is kept here per iterator,
// so a dead iterator's transform and captured scope die with it. The state
// remembers only the FIRST defining scope it saw, the env-free forcing
// hook's scope source; the lock guards that one word.
fn (mut s ProgramState) iter_closure_park(entry IterClosureEntry) &IterClosureEntry {
	if entry.scope != unsafe { nil } && s.iter_any_scope == unsafe { nil } {
		s.iter_closures_lock.lock()
		if s.iter_any_scope == unsafe { nil } {
			s.iter_any_scope = entry.scope
		}
		s.iter_closures_lock.unlock()
	}
	return &IterClosureEntry{
		...entry
	}
}

// iter_closure_any_scope is the env-free forcing hook's scope source
// (iter_force_via_state): the first parked entry's defining scope, or nil.
fn (mut s ProgramState) iter_closure_any_scope() &Scope {
	s.iter_closures_lock.rlock()
	defer { s.iter_closures_lock.runlock() }
	return s.iter_any_scope
}

// ── memo_results (the `memo` [?def] cache — gap-276, RULED: GAPS-2) ─────────
//
// Two single-operation helpers, never spanning the body: the body runs
// unlocked between a miss and its record, so two threads computing the same
// tuple both run the (pure) body and the second record overwrites the first
// with the same answer. A state built without the lock (none today) caches
// nothing.

fn (mut s ProgramState) memo_get(key string) ?cx.Node {
	if s.memo_results_lock == unsafe { nil } {
		return none
	}
	s.memo_results_lock.rlock()
	defer { s.memo_results_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.memo_results {
		v := unsafe { s.memo_results[key] }
		return v
	}
	return none
}

fn (mut s ProgramState) memo_put(key string, v cx.Node) {
	if s.memo_results_lock == unsafe { nil } {
		return
	}
	s.memo_results_lock.lock()
	defer { s.memo_results_lock.unlock() }
	s.memo_results[key] = v
}

// MemoImage is one cached argument image (cx-private#1843 §14): the node it
// images (kept alive by this entry), its canonical image, and the length of
// the image source it was hashed from (what the entry counts against
// memo_images_budget, cx-core-code#109).
struct MemoImage {
	node cx.Node
	img  string
	size int
}

// The identity image cache's bounds (cx-core-code#109). Below
// memo_image_min_bytes of source an argument is entered only when its
// identity was seen before (memo_images_seen: identities only, no node held,
// at most memo_images_seen_cap, dropped whole), so a freshly built small
// argument is imaged per call and pins nothing while one passed down
// unchanged hits from its second call on; the table holds at
// most memo_images_cap entries and memo_images_budget bytes of image source,
// and is dropped whole when an entry would pass either — the entry being
// entered always stands, so a recurrence passing one large value down
// unchanged keeps its hit (#1843 §14) and re-images it at most once per
// budget's worth of other entries.
const memo_image_min_bytes = 4096
const memo_images_cap = 256
const memo_images_budget = 8 * 1024 * 1024
const memo_images_seen_cap = 4096

// memo_image_seen reports whether `id` was seen before (and forgets it, as it
// is now being entered); a first sighting is remembered and answers false.
// An identity names no live node here, so a reused address can only enter a
// value early, never answer a wrong image: the image is always computed from
// the node being entered.
fn (mut s ProgramState) memo_image_seen(id string) bool {
	if s.memo_results_lock == unsafe { nil } {
		return false
	}
	s.memo_results_lock.lock()
	defer { s.memo_results_lock.unlock() }
	if id in s.memo_images_seen {
		s.memo_images_seen.delete(id)
		return true
	}
	if s.memo_images_seen.len >= memo_images_seen_cap {
		s.memo_images_seen = map[string]bool{}
	}
	s.memo_images_seen[id] = true
	return false
}

fn (mut s ProgramState) memo_image_get(id string) ?MemoImage {
	if s.memo_results_lock == unsafe { nil } {
		return none
	}
	s.memo_results_lock.rlock()
	defer { s.memo_results_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if id in s.memo_images {
		v := unsafe { s.memo_images[id] }
		return v
	}
	return none
}

fn (mut s ProgramState) memo_image_put(id string, v MemoImage) {
	if s.memo_results_lock == unsafe { nil } {
		return
	}
	s.memo_results_lock.lock()
	defer { s.memo_results_lock.unlock() }
	if id !in s.memo_images && (s.memo_images.len >= memo_images_cap
		|| s.memo_images_bytes + v.size > memo_images_budget) {
		s.memo_images = map[string]MemoImage{}
		s.memo_images_bytes = 0
	}
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if id in s.memo_images {
		old := unsafe { s.memo_images[id] }
		s.memo_images_bytes -= old.size
	}
	s.memo_images[id] = v
	s.memo_images_bytes += v.size
}

// ── idem_records ([idempotent] effect-boundary dedup) ───────────────────────
//
// Unlocked: SIGSEGV with V's `d.nx != 0` map-invariant panic, "[*] operand
// is not a single numeric scalar" and "unbound variable $x" inside a body
// that had both — a record read through a map mid-rehash — 4 of 10 runs.

// idem_lookup_live returns the live record for `key`, dropping an expired
// one inside the same critical section (the read-then-delete is one
// decision; `now_ns` is read from the clock BEFORE this lock is taken, so
// clock_lock and idem_records_lock never nest).
fn (mut s ProgramState) idem_lookup_live(key string, now_ns i64) ?IdemRecord {
	s.idem_records_lock.lock()
	defer { s.idem_records_lock.unlock() }
	rec := s.idem_records[key] or { return none }
	if rec.expires_ns > 0 && now_ns >= rec.expires_ns {
		s.idem_records.delete(key)
		return none
	}
	return rec
}

fn (mut s ProgramState) idem_set(key string, rec IdemRecord) {
	s.idem_records_lock.lock()
	defer { s.idem_records_lock.unlock() }
	s.idem_records[key] = rec
}

fn (mut s ProgramState) idem_delete(keys []string) {
	s.idem_records_lock.lock()
	defer { s.idem_records_lock.unlock() }
	for k in keys {
		s.idem_records.delete(k)
	}
}

// idem_snapshot copies the registry under the read lock for the erasure
// walk's needle scan (idem_matching_keys renders every outcome — that
// runs on the copy, no lock held).
fn (mut s ProgramState) idem_snapshot() map[string]IdemRecord {
	s.idem_records_lock.rlock()
	defer { s.idem_records_lock.runlock() }
	mut out := map[string]IdemRecord{}
	for k, v in s.idem_records {
		out[k] = v
	}
	return out
}

// ── pin_admitted ([requires-at] admission bracket) ──────────────────────────
//
// Written by the two journal-bound commit sites (authz:commit and the saga
// runner), both ordinary verbs a [?worker] body may call. The value is a
// live-admission COUNT: as a flag, thread A's post-body clear deleted the
// key while thread B — which had passed its OWN admission read — was still
// in its body, and B's invoke refused CXER4951 on an admitted commit.

fn (mut s ProgramState) pin_admit(src_addr string) {
	s.pin_admitted_lock.lock()
	defer { s.pin_admitted_lock.unlock() }
	s.pin_admitted[src_addr] = (s.pin_admitted[src_addr] or { 0 }) + 1
}

fn (mut s ProgramState) pin_clear(src_addr string) {
	s.pin_admitted_lock.lock()
	defer { s.pin_admitted_lock.unlock() }
	n := (s.pin_admitted[src_addr] or { 0 }) - 1
	if n <= 0 {
		s.pin_admitted.delete(src_addr)
	} else {
		s.pin_admitted[src_addr] = n
	}
}

fn (mut s ProgramState) pin_is_admitted(src_addr string) bool {
	s.pin_admitted_lock.rlock()
	defer { s.pin_admitted_lock.runlock() }
	return (s.pin_admitted[src_addr] or { 0 }) > 0
}

// ── schema registry (register-schema / validate-against) ────────────────────
//
// Unlocked: "no schema registered or pinned under `S-h1-160`" for a name
// registered a moment earlier on the same thread, and a resolved hash of
// NUL bytes and garbage — a string read through a corrupted map — 10 of 10
// runs. The two maps are one registry (name → hash → text); one lock.

fn (mut s ProgramState) schema_bind(name string, hash_hex string, text string) {
	s.schema_registry_lock.lock()
	defer { s.schema_registry_lock.unlock() }
	s.schema_bindings[name] = hash_hex
	s.schema_contents[hash_hex] = text
}

fn (mut s ProgramState) schema_hash_of(name string) ?string {
	s.schema_registry_lock.rlock()
	defer { s.schema_registry_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if name in s.schema_bindings {
		h := unsafe { s.schema_bindings[name] }
		return h
	}
	return none
}

fn (mut s ProgramState) schema_text_of(hash_hex string) ?string {
	s.schema_registry_lock.rlock()
	defer { s.schema_registry_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if hash_hex in s.schema_contents {
		t := unsafe { s.schema_contents[hash_hex] }
		return t
	}
	return none
}

// ── module_table ([?lib] loader state) ──────────────────────────────────────
//
// A `[?lib]` inside a [?worker] body loads on the worker's thread. Unlocked,
// two threads resolving at once shared the loader's in-flight cycle stack
// and refused each other with a false MODULE_CYCLE_DETECTED
// (`cx-stdlib/array → cx-stdlib/array`), 10 of 10 runs. One resolution is
// one critical section: module_resolve holds the write lock across
// resolve_lib, which is pure loader — parse plus a registry / file / HTTPS
// read, no eval_node; its recursion into transitive imports is plain
// recursion, never a re-acquire — so loads serialize across threads. The
// alias / module / scope maps get minimal-op helpers. Module SCOPE
// construction (ensure_module_scope) evaluates const bodies, so it runs
// unlocked and publishes the finished scope through module_scope_publish.
//
// Setup-time writers (register_bundled_stdlib, the harnesses' fixture
// seeding, the wasm host's load_module) run on the program thread before
// any body is spawned and keep their direct `state.module_table` access.

fn (mut s ProgramState) module_resolve(node cx.LibNode) !&Module {
	s.module_table_lock.lock()
	defer { s.module_table_lock.unlock() }
	m := resolve_lib(node, mut s.module_table)!
	return m
}

fn (mut s ProgramState) module_alias_set(prefix string, mod &Module) {
	s.module_table_lock.lock()
	defer { s.module_table_lock.unlock() }
	s.module_table.alias_modules[prefix] = unsafe { mod }
	s.module_alias_gen++
}

fn (mut s ProgramState) module_alias_get(prefix string) ?&Module {
	s.module_table_lock.rlock()
	defer { s.module_table_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if prefix in s.module_table.alias_modules {
		m := unsafe { s.module_table.alias_modules[prefix] }
		return m
	}
	// cx-core-code#378 P1: a transitive alias bound lazily loads at this read
	if prefix in s.module_table.lazy_aliases {
		li := unsafe { s.module_table.lazy_aliases[prefix] }
		s.module_table_lock.runlock()
		m, _ := li.force()
		s.module_table_lock.lock()
		if prefix !in s.module_table.alias_modules {
			s.module_table.alias_modules[prefix] = unsafe { m }
			s.module_alias_gen++
		}
		s.module_table_lock.unlock()
		s.module_table_lock.rlock()
		return m
	}
	return none
}

// module_lazy_alias_set records a transitive alias whose module is not loaded
// yet (cx-core-code#378 P1); a module already aliased under the prefix keeps it.
fn (mut s ProgramState) module_lazy_alias_set(prefix string, li &LazyImport) {
	s.module_table_lock.lock()
	defer { s.module_table_lock.unlock() }
	if prefix !in s.module_table.alias_modules && prefix !in s.module_table.lazy_aliases {
		s.module_table.lazy_aliases[prefix] = unsafe { li }
	}
}

// module_alias_names snapshots the imported call-prefixes — the §6.4.4
// non-widening allow-list an eval captures.
fn (mut s ProgramState) module_alias_names() []string {
	s.module_table_lock.rlock()
	defer { s.module_table_lock.runlock() }
	mut out := []string{}
	for alias, _ in s.module_table.alias_modules {
		out << alias
	}
	for alias, _ in s.module_table.lazy_aliases {
		if alias !in s.module_table.alias_modules {
			out << alias
		}
	}
	return out
}

// module_get_from answers the module a `[?lib]` of a module in `dir` resolved
// to — the path-form key is importer-relative (cx-private#1604).
fn (mut s ProgramState) module_get_from(source string, dir string) ?&Module {
	s.module_table_lock.rlock()
	defer { s.module_table_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if module_lib_key(s.module_table, source, dir) in s.module_table.modules {
		m := unsafe { s.module_table.modules[module_lib_key(s.module_table, source, dir)] }
		return m
	}
	return none
}

fn (mut s ProgramState) module_get(source string) ?&Module {
	s.module_table_lock.rlock()
	defer { s.module_table_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if source in s.module_table.modules {
		m := unsafe { s.module_table.modules[source] }
		return m
	}
	return none
}

fn (mut s ProgramState) module_scope_get(key string) ?&Scope {
	s.module_table_lock.rlock()
	defer { s.module_table_lock.runlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.module_table.module_scopes {
		sc := unsafe { s.module_table.module_scopes[key] }
		return sc
	}
	return none
}

// module_scope_key_of answers the key a published module scope is cached
// under (module_scope_key), or none for any other scope: a native unit's
// record names a host site's module scope by it (cx-private#2068)
fn (mut s ProgramState) module_scope_key_of(sc &Scope) ?string {
	s.module_table_lock.rlock()
	defer { s.module_table_lock.runlock() }
	for k, v in s.module_table.module_scopes {
		if voidptr(v) == voidptr(sc) {
			return k
		}
	}
	return none
}

// module_scope_publish caches a COMPLETELY built module scope. The first
// publisher wins: a second thread that built the same module's scope
// meanwhile gets the cached one back and drops its own, so every importer
// shares one scope (#19/#22) and none ever sees a half-built one.
fn (mut s ProgramState) module_scope_publish(key string, sc &Scope) &Scope {
	s.module_table_lock.lock()
	defer { s.module_table_lock.unlock() }
	// a membership test, then the read: a missed if-guard read built an error value the generated code freed again, under the lock other threads wait on (cx-core-code#225, the #209 frame)
	if key in s.module_table.module_scopes {
		existing := unsafe { s.module_table.module_scopes[key] }
		return existing
	}
	s.module_table.module_scopes[key] = unsafe { sc }
	return sc
}

// module_lockfile probes `<base_dir>/cx.lock` once (module_lock_load) and
// returns the loaded lockfile — none when absent or malformed (the schema
// resolvers treat both as "no pins", as before).
fn (mut s ProgramState) module_lockfile() ?cx.Lockfile {
	s.module_table_lock.lock()
	defer { s.module_table_lock.unlock() }
	module_lock_load(mut s.module_table) or { return none }
	return s.module_table.lockfile
}
