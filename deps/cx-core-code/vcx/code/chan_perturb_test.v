module code

// chan_perturb_test.v — cx-private#1923 §2: a channel's lock is a schedule-
// perturbation point. Under VGC_PERTURB=<per-mille> (the V fork's vgc_perturb)
// every take and release of a channel's lock may give the core up, so the stress
// corpus runs the interleavings of a send, a receive and a close that a quiet
// box never produces. Off (the default), the lock takes nothing.

fn test_a_channel_lock_is_a_perturbation_point() {
	$if vgc ? {
		mut l := new_chan_waits_lock()
		vgc_perturb_set(1000, 5)
		before := vgc_perturb_taken()
		for _ in 0 .. 100 {
			l.lock()
			l.unlock()
		}
		taken := vgc_perturb_taken() - before
		vgc_perturb_set(0, 1)
		assert taken >= 100, 'a lock and an unlock at 1000 per mille yielded ${taken} times in 100 rounds'
	}
}

fn test_off_a_channel_lock_takes_nothing() {
	$if vgc ? {
		mut l := new_chan_waits_lock()
		vgc_perturb_set(0, 1)
		before := vgc_perturb_taken()
		for _ in 0 .. 1000 {
			l.lock()
			l.unlock()
		}
		assert vgc_perturb_taken() == before
	}
}
