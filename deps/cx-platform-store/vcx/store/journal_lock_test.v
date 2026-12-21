module store

// cx-private#2037 row W1 at 64 writers: the handle's jmu was a plain mutex, and
// every writer a group commit answered slept on it — each release woke ONE
// sleeper, and the lock stood free for that thread's wake-up before the next
// append could stage. JrnLock wakes the next waiter when the lock is TAKEN, so
// it is awake and trying at the release (a hand-over that costs no wake-up);
// a waiter whose holder outlasts its trying budget sleeps and is woken by the
// release.
import sync.stdatomic
import time

struct JltShared {
mut:
	lk      &JrnLock = new_jrn_lock()
	counter int
	inside  u64
	clash   u64
}

// each round: take the lock, hold it for hold_us of work, release it, and stay
// away for away_us (an append's writer waits for its group commit)
fn jlt_worker(mut sh JltShared, rounds int, hold_us int, away_us int) {
	for _ in 0 .. rounds {
		sh.lk.@lock()
		if stdatomic.add_u64(&sh.inside, 1) != 1 {
			stdatomic.add_u64(&sh.clash, 1)
		}
		sh.counter++
		if hold_us > 0 {
			until := time.sys_mono_now() + i64(hold_us) * 1000
			for time.sys_mono_now() < until {}
		}
		stdatomic.sub_u64(&sh.inside, 1)
		sh.lk.unlock()
		if away_us > 0 {
			time.sleep(away_us * time.microsecond)
		}
	}
}

fn test_one_holder_at_a_time_and_no_waiter_is_left_asleep() {
	mut sh := &JltShared{}
	threads := 24
	rounds := 400
	mut ts := []thread{}
	for _ in 0 .. threads {
		ts << spawn jlt_worker(mut sh, rounds, 0, 0)
	}
	// every thread returns: a waiter left asleep with the lock free would hang here
	ts.wait()
	assert sh.clash == 0, '${sh.clash} times two threads held the lock at once'
	assert sh.counter == threads * rounds
	assert stdatomic.load_u64(&sh.lk.parked) == 0 && stdatomic.load_u64(&sh.lk.awake) == 0
	assert sh.lk.try_lock()
	assert !sh.lk.try_lock()
	sh.lk.unlock()
}

fn test_the_next_waiter_is_awake_when_the_lock_is_released() {
	// 16 threads, each holding the lock for 60 us of work (an append's
	// staging) and away for 1 ms between takes: the lock is wanted nearly all
	// the time, and a take that had to wait is mostly a hand-over to a thread
	// that was already awake and trying, not a wake-up after the release
	mut sh := &JltShared{}
	threads := 16
	rounds := 60
	mut ts := []thread{}
	for _ in 0 .. threads {
		ts << spawn jlt_worker(mut sh, rounds, 60, 1000)
	}
	ts.wait()
	total := u64(threads * rounds)
	assert sh.clash == 0
	assert sh.counter == int(total)
	handed := stdatomic.load_u64(&sh.lk.handed)
	slept := stdatomic.load_u64(&sh.lk.slept)
	println('takes=${total} handed=${handed} slept=${slept}')
	assert handed >= total / 4, 'only ${handed} of ${total} takes were hand-overs to a waiter already awake (${slept} sleeps)'
}

fn test_a_waiter_sleeps_when_its_holder_outlasts_its_budget_and_is_woken_by_the_release() {
	mut sh := &JltShared{}
	sh.lk.@lock()
	t := spawn jlt_worker(mut sh, 1, 0, 0)
	// well past the trying budget (300 us): the waiter is asleep by now
	for _ in 0 .. 200 {
		if stdatomic.load_u64(&sh.lk.slept) > 0 {
			break
		}
		time.sleep(1 * time.millisecond)
	}
	assert stdatomic.load_u64(&sh.lk.slept) == 1, 'the waiter did not go to sleep behind a holder that kept the lock'
	assert sh.counter == 0
	sh.lk.unlock()
	t.wait()
	assert sh.counter == 1
}
