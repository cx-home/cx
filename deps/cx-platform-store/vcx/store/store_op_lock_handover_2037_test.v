module store

// cx-private#2037 rows W1 (64 writers) and W2: with appends to disjoint
// streams staging side by side, every append still takes the store's op-lock
// four to six times for a few microseconds of work each — and behind the plain
// mutex each release woke ONE sleeper and the lock stood free for that
// thread's wake-up: W2's lock was busy 63 % of the time while thirty of its 64
// writers waited for it. One waiter now stays awake and trying (for a bounded
// time), as on a journal handle's lock (JrnLock): it takes the lock at the
// release, and the hand-over costs no wake-up.
import sync
import sync.stdatomic
import time

struct OlhShared {
mut:
	ms      &MemStore = unsafe { nil }
	counter int
	inside  u64
	clash   u64
}

fn olh_worker(mut sh OlhShared, rounds int, hold_us int, away_us int) {
	for _ in 0 .. rounds {
		store_lock_enter(mut sh.ms)
		if stdatomic.add_u64(&sh.inside, 1) != 1 {
			stdatomic.add_u64(&sh.clash, 1)
		}
		sh.counter++
		if hold_us > 0 {
			until := time.sys_mono_now() + i64(hold_us) * 1000
			for time.sys_mono_now() < until {}
		}
		stdatomic.sub_u64(&sh.inside, 1)
		store_lock_exit(mut sh.ms)
		if away_us > 0 {
			time.sleep(away_us * time.microsecond)
		}
	}
}

fn test_the_op_lock_is_handed_to_a_waiter_that_is_awake_2037() {
	mut sh := &OlhShared{
		ms: &MemStore{
			op_lock: sync.new_mutex()
		}
	}
	// 16 threads, each holding the lock for 60 us of work (an append's stage)
	// and away for 1 ms between takes: a take that had to wait is mostly a
	// hand-over to the thread already trying, not a wake-up after the release
	threads := 16
	rounds := 60
	mut ts := []thread{}
	for _ in 0 .. threads {
		ts << spawn olh_worker(mut sh, rounds, 60, 1000)
	}
	ts.wait()
	total := u64(threads * rounds)
	assert sh.clash == 0, '${sh.clash} times two threads held the op-lock at once'
	assert sh.counter == int(total)
	handed := stdatomic.load_u64(&sh.ms.op_jl.handed)
	slept := stdatomic.load_u64(&sh.ms.op_jl.slept)
	println('takes=${total} handed=${handed} slept=${slept}')
	assert handed >= total / 4, 'only ${handed} of ${total} takes were hand-overs to a waiter already awake (${slept} sleeps)'
	assert stdatomic.load_u64(&sh.ms.lock_waiters) == 0
	assert stdatomic.load_u64(&sh.ms.op_jl.parked) == 0 && stdatomic.load_u64(&sh.ms.op_jl.awake) == 0
	// the lock is still the owner's to enter again, and one exit an enter
	store_lock_enter(mut sh.ms)
	store_lock_enter(mut sh.ms)
	assert sh.ms.lock_depth == 2
	store_lock_exit(mut sh.ms)
	store_lock_exit(mut sh.ms)
	assert store_try_enter(mut sh.ms)
	store_lock_exit(mut sh.ms)
}

fn test_a_waiter_behind_a_long_holder_sleeps_and_is_woken_by_the_release_2037() {
	mut sh := &OlhShared{
		ms: &MemStore{
			op_lock: sync.new_mutex()
		}
	}
	store_lock_enter(mut sh.ms)
	t := spawn olh_worker(mut sh, 1, 0, 0)
	// well past the trying budget (300 us): the waiter is asleep by now
	for _ in 0 .. 200 {
		if stdatomic.load_u64(&sh.ms.op_jl.slept) > 0 {
			break
		}
		time.sleep(1 * time.millisecond)
	}
	assert stdatomic.load_u64(&sh.ms.op_jl.slept) == 1, 'the waiter did not go to sleep behind a holder that kept the lock'
	assert sh.counter == 0
	store_lock_exit(mut sh.ms)
	t.wait()
	assert sh.counter == 1
}
