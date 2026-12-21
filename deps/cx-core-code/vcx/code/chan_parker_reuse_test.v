module code

import time

// chan_parker_reuse_test.v — cx-core-code#133: a blocked channel op made a
// fresh parker (a mutex and a cond initialised, then destroyed) per wait —
// 400,000 for a doubleselect run of 100,000 values. The thread now keeps its
// idle parker in a slot (its worker record's, or the program's) and its next
// wait takes it back: the wait's state cleared, the mutex and cond kept. A
// full slot keeps the parker it holds (the other is destroyed); a finished
// worker's slot is emptied (chan_parker_drop).

fn test_a_parker_given_back_is_the_next_one_taken_with_its_state_cleared() {
	mut slot := voidptr(unsafe { nil })
	mut p := chan_parker_take(voidptr(&slot))
	assert !isnil(p)
	assert isnil(slot)
	// a wait's state, as chan_wait_begin and a post leave it
	p.armed = 1
	p.woken = 1
	p.reg_idx = 7
	p.checking = 1
	p.role = .recv
	p.tok = 42
	p.posted = true
	chan_parker_give(voidptr(&slot), p)
	$if windows {
		assert isnil(slot) // a semaphore's pending posts would carry over: never reused
		return
	}
	assert slot == voidptr(p)
	q := chan_parker_take(voidptr(&slot))
	assert voidptr(q) == voidptr(p), 'the next wait made a new parker instead of taking the idle one'
	assert isnil(slot)
	assert q.armed == 0 && q.woken == 0 && q.checking == 0 && !q.posted
	assert q.reg_idx == -1 && q.tok == 0 && q.role == .any && isnil(q.pending)
}

fn test_a_full_slot_keeps_its_parker_and_a_drop_empties_it() {
	$if windows {
		return
	}
	mut slot := voidptr(unsafe { nil })
	a := chan_parker_take(voidptr(&slot))
	b := chan_parker_take(voidptr(&slot))
	assert voidptr(a) != voidptr(b)
	chan_parker_give(voidptr(&slot), a)
	chan_parker_give(voidptr(&slot), b) // the slot holds a: b is destroyed
	assert slot == voidptr(a)
	chan_parker_drop(voidptr(&slot))
	assert isnil(slot)
	chan_parker_drop(voidptr(&slot)) // an empty slot: nothing to do
	assert isnil(slot)
}

fn test_no_slot_makes_a_fresh_parker_each_wait() {
	p := chan_parker_take(unsafe { nil })
	q := chan_parker_take(unsafe { nil })
	assert !isnil(p) && !isnil(q) && voidptr(p) != voidptr(q)
	chan_parker_give(unsafe { nil }, p)
	chan_parker_give(unsafe { nil }, q)
}

// A wait spins (yielding its core) before it sleeps, and a post signals the
// cond only when its owner sleeps in it (cx-core-code#133). A post that lands
// before the wait is taken at once and leaves no hint behind; a post that
// lands after the spin gave up still wakes the sleeper.
fn test_a_post_before_the_wait_is_taken_at_once_and_clears_its_hint() {
	$if windows {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	p.post()
	// the word park (macOS, Linux) keeps the post in the hint word alone
	assert (p.posted || chan_park_word) && p.hint == 1 && !p.sleeping
	t0 := time.now()
	assert p.wait_for(10 * time.second), 'a pending post was not taken'
	assert time.since(t0) < 2 * time.second
	assert !p.posted && p.hint == 0 && !p.sleeping
	// nothing pending now: a short wait times out and answers false
	assert !p.wait_for(2 * time.millisecond)
	chan_parker_give(unsafe { nil }, p)
}

fn post_after(p &ChanParker, d time.Duration) {
	time.sleep(d)
	mut pp := unsafe { p }
	pp.post()
}

fn test_a_post_after_the_spin_wakes_the_sleeping_owner() {
	$if windows {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	for _ in 0 .. 20 {
		th := spawn post_after(p, 5 * time.millisecond)
		t0 := time.now()
		assert p.wait_for(10 * time.second), 'the post did not end the wait'
		assert time.since(t0) < 5 * time.second, 'the sleeping owner was not signalled'
		th.wait()
		assert !p.posted && p.hint == 0 && !p.sleeping
	}
	chan_parker_give(unsafe { nil }, p)
}

fn test_posts_racing_the_spin_are_never_lost() {
	$if windows {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	for i in 0 .. 200 {
		th := spawn post_after(p, (i % 4) * 10 * time.microsecond)
		assert p.wait_for(10 * time.second), 'post ${i} was lost'
		th.wait()
	}
	chan_parker_give(unsafe { nil }, p)
}
