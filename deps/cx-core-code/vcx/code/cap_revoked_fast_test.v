module code

// cap_revoked_fast_test.v — cx-private#1923, csv-aggregate on k cores. Every
// capability check (cap_allowed: each $io:tell, each pulled csv row) asked
// cap_thread_revoked, which took the revoked-thread registry's read lock even
// when no thread was revoked; k workers checking per row bounced the lock's
// reader count between cores: at k = 16, 84 % of the run's samples sat in
// pthread_rwlock_rdlock / unlock (2,000,000 rows, box-2, Time Profiler), and the
// CPU per row rose 10x over k = 1. With no thread revoked the check now reads
// one counter and takes no lock; a revoked thread is still denied, and only it.

fn test_no_revoked_thread_answers_without_the_lock_on_every_thread() {
	reads0 := cap_revoked_locked_reads()
	mut ths := []thread int{}
	for _ in 0 .. 8 {
		ths << spawn fn () int {
			mut revoked := 0
			for _ in 0 .. 20_000 {
				if cap_thread_revoked() {
					revoked++
				}
			}
			return revoked
		}()
	}
	mut revoked := 0
	for t in ths {
		revoked += t.wait()
	}
	assert revoked == 0, '${revoked} checks read a thread as revoked'
	locked := cap_revoked_locked_reads() - reads0
	assert locked == 0, '${locked} of ${8 * 20_000} checks took the registry lock'
}

fn test_a_revoked_thread_is_denied_and_no_other() {
	me := cap_thread_id()
	assert !cap_thread_revoked()
	caps_revoke_thread(me + 1)
	assert !cap_thread_revoked(), 'another thread revoked denied this one'
	caps_revoke_thread(me)
	assert cap_thread_revoked(), 'a revoked thread was not denied'
	assert !cap_allowed('read'), 'a revoked thread kept read'
	caps_unrevoke_thread(me)
	assert !cap_thread_revoked(), 'an unrevoked thread is still denied'
	caps_unrevoke_thread(me + 1)
	caps_unrevoke_thread(me + 1)
	reads0 := cap_revoked_locked_reads()
	assert !cap_thread_revoked()
	assert cap_revoked_locked_reads() == reads0, 'after the last unrevoke a check still took the lock'
}
