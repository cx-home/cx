module code

import time

// chan_parker_word_test.v — cx-core-code#133: a channel parker slept on a
// pthread cond under its mutex, so every hand-off paid the cond's kernel calls
// plus a contended mutex: doubleselect 100000 spent 35 % of its CPU samples in
// the cond wait and signal and 21 % in mutex waits and drops (solo, box-2), and
// 28 copies at once on box-p read 1.09-1.13 of CPython 3.12's batch wall (bar
// 1.02). On macOS and Linux the parker now sleeps and wakes on its hint word:
// 0 nothing pending, 1 posted, 2 the owner asleep on it — one kernel call a
// side, no mutex.

fn word_owner_wait(p &ChanParker) bool {
	mut pp := unsafe { p }
	return pp.wait_for(10 * time.second)
}

fn word_post_after(p &ChanParker, d time.Duration) {
	time.sleep(d)
	mut pp := unsafe { p }
	pp.post()
}

// word_park_box: the boxes whose parker sleeps on its word
fn word_park_box() bool {
	$if macos || linux {
		return true
	}
	return false
}

fn test_an_owner_asleep_on_its_parker_reads_2_and_a_post_wakes_it() {
	if !word_park_box() {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	for round in 0 .. 5 {
		th := spawn word_owner_wait(p)
		t0 := time.now()
		for C.atomic_load_u32(&p.hint) != 2 {
			assert time.since(t0) < 5 * time.second, 'round ${round}: the owner never slept on its word (hint ${C.atomic_load_u32(&p.hint)})'
			time.sleep(200 * time.microsecond)
		}
		p.post()
		assert th.wait(), 'round ${round}: the woken owner did not see the post'
		assert time.since(t0) < 5 * time.second, 'round ${round}: the post did not wake the owner'
		assert C.atomic_load_u32(&p.hint) == 0, 'round ${round}: the word was not taken back to 0'
	}
	chan_parker_give(unsafe { nil }, p)
}

fn test_a_post_before_the_wait_is_taken_without_sleeping() {
	if !word_park_box() {
		return
	}
	mut p := chan_parker_take(unsafe { nil })
	p.post()
	assert C.atomic_load_u32(&p.hint) == 1
	t0 := time.now()
	assert p.wait_for(10 * time.second), 'a pending post was not taken'
	assert time.since(t0) < 2 * time.second
	assert C.atomic_load_u32(&p.hint) == 0
	// nothing pending: a short wait times out, answers false, leaves 0
	assert !p.wait_for(3 * time.millisecond)
	assert C.atomic_load_u32(&p.hint) == 0
	chan_parker_give(unsafe { nil }, p)
}

fn test_posts_racing_the_word_park_are_never_lost() {
	mut p := chan_parker_take(unsafe { nil })
	for i in 0 .. 400 {
		th := spawn word_post_after(p, (i % 5) * 20 * time.microsecond)
		assert p.wait_for(10 * time.second), 'post ${i} was lost'
		th.wait()
	}
	chan_parker_give(unsafe { nil }, p)
}
