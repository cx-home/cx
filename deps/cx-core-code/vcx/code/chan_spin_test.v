module code

import time

// chan_spin_test.v — cx-core-code#133: a channel wait yields its core a
// bounded number of times before it sleeps, so a hand-off whose peer answers
// within the spin skips the sleep and the wake. Where the box runs more
// threads than cores the spin only lengthens the run queue the peer waits
// in: a yield that keeps the core away longer than chan_spin_slow_yield stops
// the spin, and every wait of the program skips it until chan_spin_rest has
// passed. The channel's meaning (code.md §10.4: a send meets a receiver, FIFO,
// a close) does not depend on the spin: a wait that skips it sleeps and is
// woken by the same post.

// spin_rest_clear ends a rest the test set: the monotonic clock counts from
// the program's start, so no `now` the test passes is far from 0.
fn spin_rest_clear() {
	mut st := unsafe { chan_spin_state }
	C.atomic_store_u64(&st.rest_until, 0)
}

fn test_a_fast_yield_inside_the_cap_spins_on() {
	assert chan_spin_next(1_000, 10_000) == .go_on
	assert chan_spin_next(u64(chan_spin_slow_yield), u64(chan_spin_cap)) == .go_on, 'both bounds are inclusive'
}

fn test_a_spent_cap_sleeps() {
	assert chan_spin_next(1_000, u64(chan_spin_cap) + 1) == .sleep
}

fn test_a_slow_yield_rests_even_inside_the_cap() {
	assert chan_spin_next(u64(chan_spin_slow_yield) + 1, 0) == .rest
	assert chan_spin_next(u64(5 * time.millisecond), u64(chan_spin_cap) + 1) == .rest, 'a slow yield rests the program, not just this wait'
}

fn test_a_rest_closes_the_spin_for_its_span_then_it_opens_again() {
	if chan_spin_iters <= 0 {
		assert !chan_spin_open(time.sys_mono_now()) // CX_CHAN_SPIN=0: never open
		return
	}
	now := time.sys_mono_now()
	assert chan_spin_open(now)
	chan_spin_rest_from(now)
	assert !chan_spin_open(now)
	assert !chan_spin_open(now + u64(chan_spin_rest) - 1)
	assert chan_spin_open(now + u64(chan_spin_rest))
	spin_rest_clear() // leave the program's waits open for the tests after this one
	assert chan_spin_open(now)
}

fn test_a_resting_wait_still_takes_a_post_from_another_thread() {
	mut slot := voidptr(unsafe { nil })
	mut p := chan_parker_take(voidptr(&slot))
	chan_spin_rest_from(time.sys_mono_now())
	t := spawn fn (mut p ChanParker) {
		time.sleep(2 * time.millisecond)
		p.post()
	}(mut p)
	assert p.wait_for(5 * time.second), 'the post wakes the sleeping wait'
	t.wait()
	assert !p.wait_for(1 * time.millisecond), 'the post was consumed'
	spin_rest_clear()
	chan_parker_give(voidptr(&slot), p)
}
