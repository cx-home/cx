module code

import time

// chan_parker_wake_test.v — cx-core-code#133: a post signalled its owner's
// cond while it held the parker's mutex, so the woken owner left the kernel
// only to block on that mutex until the poster released it: two kernel sleeps
// and wakes per channel hand-off. doubleselect 100000, 28 copies at once on
// box-p, read 1.13 of CPython 3.12's batch wall (bar 1.02), with 1,143
// thread-samples of one copy in __psynch_mutexwait beside 9,951 in the cond
// wait. A post now sets its flag under the mutex (post_flag, which answers
// whether the owner sleeps) and signals after releasing it.

fn C.pthread_mutex_trylock(voidptr) i32

fn wake_post_after(p &ChanParker, d time.Duration) {
	time.sleep(d)
	mut pp := unsafe { p }
	pp.post()
}

fn owner_wait(p &ChanParker) bool {
	mut pp := unsafe { p }
	return pp.wait_for(10 * time.second)
}

// sleeping_now reads the owner's sleeping mark under the parker's mutex.
fn sleeping_now(mut p ChanParker) bool {
	C.pthread_mutex_lock(voidptr(&p.mtx[0]))
	s := p.sleeping
	C.pthread_mutex_unlock(voidptr(&p.mtx[0]))
	return s
}

fn test_a_post_flags_a_sleeping_owner_with_the_mutex_released_before_the_signal() {
	$if windows {
		return
	}
	// a parker on the word park (macOS, Linux) never sleeps on the cond:
	// chan_parker_word_test.v grades it
	if chan_park_word {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	for round in 0 .. 5 {
		th := spawn owner_wait(p)
		t0 := time.now()
		for !sleeping_now(mut p) {
			assert time.since(t0) < 5 * time.second, 'round ${round}: the owner never slept'
			time.sleep(200 * time.microsecond)
		}
		// the flag is set and the owner named as sleeping ...
		assert p.post_flag(), 'round ${round}: a sleeping owner was not reported as one'
		// ... and post_flag has given the mutex back: the signal that follows
		// wakes an owner that can take it at once
		assert C.pthread_mutex_trylock(voidptr(&p.mtx[0])) == 0, 'round ${round}: post_flag returned holding the parker mutex'
		assert p.posted && p.hint == 1
		C.pthread_mutex_unlock(voidptr(&p.mtx[0]))
		C.pthread_cond_signal(voidptr(&p.cond[0]))
		assert th.wait(), 'round ${round}: the signalled owner did not see the post'
		assert time.since(t0) < 5 * time.second
		assert !p.posted && p.hint == 0 && !p.sleeping
	}
	chan_parker_give(unsafe { nil }, p)
}

fn test_a_post_to_an_owner_not_sleeping_asks_for_no_signal() {
	$if windows {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	assert !p.post_flag(), 'an owner not in the cond wait needs no signal'
	assert p.posted && p.hint == 1
	assert C.pthread_mutex_trylock(voidptr(&p.mtx[0])) == 0
	C.pthread_mutex_unlock(voidptr(&p.mtx[0]))
	assert p.wait_for(10 * time.second), 'the pending post was lost'
	chan_parker_give(unsafe { nil }, p)
}

fn test_posts_from_many_threads_racing_the_owner_are_never_lost() {
	$if windows {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	for i in 0 .. 400 {
		th := spawn wake_post_after(p, (i % 5) * 20 * time.microsecond)
		assert p.wait_for(10 * time.second), 'post ${i} was lost'
		th.wait()
	}
	chan_parker_give(unsafe { nil }, p)
}
