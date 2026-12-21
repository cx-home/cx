@[has_globals]
module code

import time
import sync.stdatomic

// The serve gate (cx-core-code#98): a sched callback (the writer) never runs
// beside a request handler (a reader). Each case drives the gate from two real
// threads, the way the listener's executors and the serving fiber do.

__global (
	sg_test_entered u64
	sg_test_left    u64
	sg_test_hold_ms i64
)

fn sg_test_reader() {
	serve_gate_enter()
	stdatomic.store_u64(&sg_test_entered, 1)
	time.sleep(sg_test_hold_ms * time.millisecond)
	stdatomic.store_u64(&sg_test_left, 1)
	serve_gate_leave()
}

fn sg_test_reset(hold_ms i64) {
	stdatomic.store_u64(&sg_test_entered, 0)
	stdatomic.store_u64(&sg_test_left, 0)
	sg_test_hold_ms = hold_ms
}

fn sg_test_wait_for(flag &u64, max_ms int) bool {
	for _ in 0 .. max_ms / 5 {
		if stdatomic.load_u64(flag) == 1 {
			return true
		}
		time.sleep(5 * time.millisecond)
	}
	return stdatomic.load_u64(flag) == 1
}

fn test_a_thread_that_holds_nothing_yields_nothing() {
	assert !serve_gate_in_handler()
	h := serve_gate_yield()
	assert h.rdepth == 0 && h.wdepth == 0
	serve_gate_resume(h)
	assert !serve_gate_in_handler()
}

fn test_a_handler_is_marked_and_reentrant() {
	serve_gate_enter()
	assert serve_gate_in_handler()
	serve_gate_enter()
	serve_gate_leave()
	assert serve_gate_in_handler()
	// a handler's safepoint gives the gate up for the wait and takes it back
	h := serve_gate_yield()
	assert !serve_gate_in_handler()
	assert stdatomic.load_u64(&g_serve_gate_inflight) == 0
	serve_gate_resume(h)
	assert serve_gate_in_handler()
	serve_gate_leave()
	assert !serve_gate_in_handler()
	assert stdatomic.load_u64(&g_serve_gate_inflight) == 0
}

fn test_a_callback_waits_for_the_request_in_flight() {
	sg_test_reset(300)
	spawn sg_test_reader()
	assert sg_test_wait_for(&sg_test_entered, 2000)
	assert serve_gate_write_enter(), 'the request drained well inside the bound'
	// the callback ran only after the handler returned
	assert stdatomic.load_u64(&sg_test_left) == 1
	serve_gate_write_leave()
}

fn test_a_request_waits_while_a_callback_runs_and_enters_at_its_safepoint() {
	assert serve_gate_write_enter()
	sg_test_reset(0)
	spawn sg_test_reader()
	time.sleep(150 * time.millisecond)
	assert stdatomic.load_u64(&sg_test_entered) == 0, 'a request ran beside the callback'
	// the callback blocks (a safepoint): the request runs during the wait
	h := serve_gate_yield()
	assert h.wdepth == 1
	assert sg_test_wait_for(&sg_test_left, 2000), 'the request never ran during the callback wait'
	serve_gate_resume(h)
	serve_gate_write_leave()
}

fn test_a_yielding_callback_hands_the_process_caps_back() {
	base := caps_snapshot()
	assert serve_gate_write_enter()
	mut narrowed := i64(0)
	callback_caps := voidptr(&narrowed)
	caps_restore(callback_caps)
	h := serve_gate_yield()
	assert caps_snapshot() == base, 'requests during the wait must not see the callback effects'
	serve_gate_resume(h)
	assert caps_snapshot() == callback_caps
	caps_restore(base)
	serve_gate_write_leave()
}

fn test_a_request_that_never_drains_defers_the_callback_without_deadlock() {
	sg_test_reset(1600)
	spawn sg_test_reader()
	assert sg_test_wait_for(&sg_test_entered, 2000)
	t0 := time.sys_mono_now()
	assert !serve_gate_write_enter(), 'the writer must give up at the bound'
	assert i64(time.sys_mono_now() - t0) >= 900 * 1_000_000
	// the gate is open again while the writer backs off
	assert stdatomic.load_u64(&g_serve_gate_closed) == 0
	assert !serve_gate_write_enter(), 'inside the back-off the writer does not close the gate'
	assert sg_test_wait_for(&sg_test_left, 3000)
	time.sleep(150 * time.millisecond)
	assert serve_gate_write_enter()
	serve_gate_write_leave()
}

// cx-core-code#101: a command's [effects] admission narrows the calling
// thread's set only — a request handler on another executor thread keeps the
// process grant — and a thread the narrowed body spawns adopts the narrowing.
fn test_an_effects_narrowing_is_the_calling_threads() {
	caps_set_all()
	saved := caps_push_effects_narrowed(['clock'], unsafe { nil })
	assert !cap_allowed('read')
	other := spawn fn () bool {
		return cap_allowed('read')
	}()
	assert other.wait(), 'another thread lost a capability the process holds'
	spawned := spawn fn (c CapCarry) bool {
		caps_thread_adopt(c)
		return cap_allowed('read')
	}(cap_thread_carry())
	assert !spawned.wait(), 'a spawned thread shed its spawner narrowing'
	caps_restore(saved)
	assert cap_allowed('read')
	caps_set_empty()
}
