module store

import sync
import sync.stdatomic
import time

// cx-platform-store#67: a thread that takes the store's op lock again the
// moment it lets it go (a voter applying a backlog entry by entry, each under
// the lock) kept a daemon request thread waiting on the same lock — an
// `aliases` read on the store wire, the ownership move's attach — past its
// 30 s reply budget. Neither the macOS nor the glibc mutex hands a released
// lock to a waiter: the releasing thread wins the re-take. The op lock now
// hands off: a thread that re-takes it while another waits first lets that
// one in (bounded), so a waiter's wait is about one holder's turn.

struct LhLoop {
mut:
	stop  u64
	turns u64
}

fn lh_retake_loop(mut ms MemStore, mut l LhLoop) {
	for stdatomic.load_u64(&l.stop) == 0 {
		store_lock_enter(mut ms)
		t := time.sys_mono_now()
		for time.sys_mono_now() - t < 200_000 {
		}
		store_lock_exit(mut ms)
		stdatomic.add_u64(&l.turns, 1)
	}
}

fn test_a_waiter_gets_the_op_lock_from_a_thread_that_retakes_it_in_a_loop() {
	mut ms := &MemStore{
		op_lock: sync.new_mutex()
	}
	mut l := &LhLoop{}
	th := spawn lh_retake_loop(mut ms, mut l)
	time.sleep(20 * time.millisecond)
	mut worst := i64(0)
	for _ in 0 .. 40 {
		t0 := time.sys_mono_now()
		store_lock_enter(mut ms)
		w := i64(time.sys_mono_now() - t0)
		store_lock_exit(mut ms)
		if w > worst {
			worst = w
		}
		time.sleep(time.millisecond)
	}
	stdatomic.store_u64(&l.stop, 1)
	th.wait()
	assert stdatomic.load_u64(&l.turns) > 40, 'the looping holder ran ${l.turns} turns'
	// one holder's turn is 0.2 ms; the hand-off is bounded at 5 ms
	assert worst < i64(50_000_000), 'a waiter waited ${worst / 1000} us for the op lock against a re-taking holder'
}
