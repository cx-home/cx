module code

// scrub_thread_alloc_test.v — cx-home/v#62 (template-render and json-codec at k=16..28,
// cx-private#1923): the evaluator's dead-stack scrub (scrub_point, fold_scrub_after_step;
// cx-private#1869, #1924) zeroes 256 KB below a frame when ITS OWN thread allocated a quarter
// megabyte since its last scrub — a stale slot names a value this thread built. It read
// gc_total_allocated, every thread's allocation, which also walks every thread's slot: with
// k mutators each one scrubbed k times as often as its own work asks, and every scrub point
// read k slots their owners write on each allocation (template-render's CPU per unit 132 us
// at k=12, 238 us at k=28; the scrub's memset ~9 % of the CPU at k=20). The scrub's count is
// this thread's: another thread's allocation does not bring a scrub due.

@[noinline]
fn scrub_test_churn(n int) int {
	mut total := 0
	for i in 0 .. n {
		s := 'y'.repeat(240 + i % 16)
		total += s.len
	}
	return total
}

fn scrub_test_other(n int) u64 {
	b := scrub_alloc_now()
	scrub_test_churn(n)
	return scrub_alloc_now() - b
}

fn test_another_threads_allocation_brings_no_scrub_due() {
	base := scrub_alloc_now()
	t := spawn scrub_test_other(16384) // ~4 MB in another thread
	theirs := t.wait()
	mine := scrub_alloc_now() - base
	assert theirs >= fold_scrub_min_alloc, 'the other thread counted ${theirs}'
	assert mine < fold_scrub_min_alloc, 'this thread counted ${mine} B of another thread allocation: a scrub would be due'
}

fn test_this_threads_own_quarter_megabyte_brings_a_scrub_due() {
	base := scrub_alloc_now()
	scrub_test_churn(2048) // ~512 KB here
	assert scrub_alloc_now() - base >= fold_scrub_min_alloc
}

// A server's handler allocates a few kilobytes a request, so its own quarter megabyte comes
// due only every few dozen requests, while the collector runs every millisecond or two: the
// handler's dead stack kept naming old requests' values across many collections (server peak
// +0.1-0.6 MB over the head at C=256, misc-epic-72, where every scrub point read every
// thread's count). A collection since this thread's last scrub brings a scrub due as soon
// as this thread has allocated again, so a stale slot outlives at most one collection.
fn test_a_collection_since_the_last_scrub_brings_a_scrub_due_after_any_allocation() {
	scrub_test_churn(2048) // a quarter megabyte and more: the next scrub point scrubs
	scrub_point()
	settled := C.cx_scrub_mark()
	scrub_test_churn(4) // ~1 KB, no collection: nothing due
	scrub_point()
	assert C.cx_scrub_mark() == settled, 'a small allocation with no collection since brought a scrub'
	gc_collect()
	scrub_test_churn(4) // ~1 KB after the collection
	now := scrub_alloc_now()
	scrub_point()
	assert C.cx_scrub_mark() == now, 'a collection since the last scrub and an allocation since brought no scrub (mark ${C.cx_scrub_mark()}, now ${now}, settled ${settled})'
	scrub_test_churn(4)
	again := C.cx_scrub_mark()
	scrub_point() // the same collection does not bring a second scrub
	assert C.cx_scrub_mark() == again, 'one collection brought two scrubs'
}

// A handler's 64 KB of its own allocation brings scrub_point's scrub due with no collection
// between (scrub_point_min_alloc): at a quarter megabyte a server handler's dead stack named the
// last few dozen requests' values at each collection, http-json-echo k=28 C=256 about 1 MB of
// peak over the head's process-wide count (misc-epic-74/-75).
fn test_this_threads_own_64kb_brings_scrub_points_scrub_due() {
	mut tries := 0
	for tries < 5 {
		tries++
		scrub_test_churn(2048)
		scrub_point()
		settled := C.cx_scrub_mark()
		cyc := gc_cycles()
		scrub_test_churn(320) // ~80 KB here, under fold_scrub_min_alloc
		now := scrub_alloc_now()
		scrub_point()
		if gc_cycles() != cyc {
			continue // a collection ran: the cycle rule would scrub anyway; read again
		}
		assert now - settled >= scrub_point_min_alloc, 'the churn counted ${now - settled} B'
		assert now - settled < fold_scrub_min_alloc
		assert C.cx_scrub_mark() == now, '${now - settled} B of this thread brought no scrub (mark ${C.cx_scrub_mark()}, now ${now})'
		return
	}
	assert false, 'a collection ran in each of 5 tries'
}

// The fold's scrub comes due on a step that builds one large answer (train 57: a walker fold
// whose step ignores its accumulator, fold_dead_acc_memory_test, peaked 69.3 MB against a bound
// under 61.8 MB once the fold counted gc_thread_allocated). A large object is carved straight
// from the heap and counted in the process-wide total only, never in its thread's slot, so a
// step whose answer is one big array moved its thread's count by almost nothing and the dead
// stack kept the previous step's answer named through the next step's collection.
fn test_a_steps_large_answer_brings_the_folds_scrub_due() {
	base := fold_alloc_now()
	big := []u8{len: 4 * 1024 * 1024}
	moved := fold_alloc_now() - base
	assert big.len == 4 * 1024 * 1024
	assert moved >= fold_scrub_min_alloc, 'a 4 MB answer moved the fold scrub count by ${moved} B: the scrub would not come due'
}

// The fold's scrub is this thread's too (cx-private#1923 §1, misc-epic-117): it read the process-wide
// count because a large answer was counted there only; with the fork counting a large object in its
// thread's slot, the process-wide count only made every [par k] worker's fold scrub 256 KB of stack
// k times as often as its own steps ask — json-codec 1 KB at k=28 spent ~10 % of its CPU in that
// memset, none at k=1. Another thread's allocation does not bring a fold's scrub due.
fn test_another_threads_allocation_brings_no_fold_scrub_due() {
	base := fold_alloc_now()
	t := spawn scrub_test_other(16384) // ~4 MB in another thread
	theirs := t.wait()
	mine := fold_alloc_now() - base
	assert theirs >= fold_scrub_min_alloc, 'the other thread counted ${theirs}'
	assert mine < fold_scrub_min_alloc, 'the fold scrub count moved ${mine} B on another thread allocation: a scrub would be due'
}
