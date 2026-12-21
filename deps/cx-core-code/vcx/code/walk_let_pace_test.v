module code

// walk_let_pace_test.v — https://github.com/cx-home/cx-core-code/issues/385 P3c walk-let-pace
// (design-core385b, issuecomment-7540282697). walk_let_scrub (a walker [?let] binding's scrub,
// cx-private#2052) shares cx_scrub_mark with scrub_point and fired when the thread allocated
// kid_scrub_min_alloc (1 MiB) since the mark. P3a paces scrub_point's due up to that same
// 1 MiB cap on the issue's bus loop, so both came due at the same allocation and whichever ran
// first after the crossing took it: walk_let_scrub's asking scrub (a mincore every call) took
// 11-17 samples a read on box-p (P2: 0-1). walk_let_scrub now fires at
// max(kid_scrub_min_alloc, 2 x the thread's scrub_point due): a thread paced to a 1 MiB due
// gets 2 MiB, so scrub_point's kept scrub resets the mark first; a thread whose scrub_point
// has not paced (64 KB, #2052's walker recursion calls no scrub_point) keeps 1 MiB.
//
// A walk_let_scrub fired when it moved the mark. Each case runs in a fresh thread (the
// mark and the due are per thread), with no collection in its loop (goal floored and
// trigger held, as scrub_pace_test), so no collection clause of scrub_point moves the mark.

const wlp_kb = u64(1024)
const wlp_mb = u64(1024 * 1024)

@[noinline]
fn wlp_step(n int) int {
	s := 'w'.repeat(n)
	return s.len
}

// walk_let_scrub's fires over 64 steps of ~128 KB, each a walker binding (walk_let_scrub)
// and then a scrub point, on a thread whose scrub_point due is 1 MiB (P3a's cap).
fn wlp_paced_thread() int {
	floor := gc_set_goal_floor_mb(256)
	h := gc_hold_trigger_mb(192)
	C.cx_scrub_due_set(wlp_mb)
	C.cx_scrub_mark_set(scrub_alloc_now())
	mut fires := 0
	for _ in 0 .. 64 {
		wlp_step(int(128 * wlp_kb))
		C.cx_scrub_due_set(wlp_mb)
		before := C.cx_scrub_mark()
		walk_let_scrub()
		if C.cx_scrub_mark() != before {
			fires++
		}
		scrub_point()
	}
	gc_release_trigger(h)
	gc_set_goal_floor_mb(floor)
	return fires
}

// walk_let_scrub's fires over 4 steps of 1.1 MiB on a fresh thread (due 64 KB) that calls no
// scrub_point: #2052's walker recursion.
fn wlp_unpaced_thread() int {
	floor := gc_set_goal_floor_mb(256)
	h := gc_hold_trigger_mb(192)
	C.cx_scrub_mark_set(scrub_alloc_now())
	mut fires := 0
	for _ in 0 .. 4 {
		wlp_step(int(wlp_mb + wlp_mb / 10))
		before := C.cx_scrub_mark()
		walk_let_scrub()
		if C.cx_scrub_mark() != before {
			fires++
		}
	}
	gc_release_trigger(h)
	gc_set_goal_floor_mb(floor)
	return fires
}

fn test_a_paced_scrub_point_takes_the_crossing_before_walk_let_scrub() {
	t := spawn wlp_paced_thread()
	fires := t.wait()
	assert fires <= 1, 'walk_let_scrub fired ${fires} times over 64 x 128 KB steps with scrub_point due 1 MiB (want <= 1: scrub_point resets the mark first)'
}

fn test_an_unpaced_thread_keeps_walk_let_scrubs_megabyte() {
	t := spawn wlp_unpaced_thread()
	fires := t.wait()
	assert fires == 4, 'walk_let_scrub fired ${fires} times over 4 x 1.1 MiB steps on a thread with no scrub_point (want 4: the 1 MiB threshold stands)'
}
