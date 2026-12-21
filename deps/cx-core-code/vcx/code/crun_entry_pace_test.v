module code

// crun_entry_pace_test.v — https://github.com/cx-home/cx-core-code/issues/385 P3d (design-core385c,
// issuecomment-7543522112). A compiled run's outermost entry (crun_outer_enter) scrubs its zeroed
// range again once the thread allocated crun_scrub_min_alloc (1 MiB) since its marks, or a
// collection ran since them. P3a paces scrub_point's due up to that same 1 MiB on the issue's bus
// loop, so every MiB paid two kept scrubs — scrub_point's and the entry's (45 % of the samples
// left after P3c). The entry now comes due at max(crun_scrub_min_alloc, 2 x the thread's
// scrub_point due), the rule P3c gave walk_let_scrub: a thread paced to 1 MiB gets 2 MiB; a
// thread whose scrub_point has not paced (64 KB) keeps 1 MiB.
//
// Each case runs in a fresh thread (the marks and the due are per thread), with no collection
// in its loop (goal floored and trigger held, as walk_let_pace_test), so the collection clause
// does not bring the entry due.

const cep_kb = u64(1024)
const cep_mb = u64(1024 * 1024)

@[noinline]
fn cep_step(n int) int {
	s := 'e'.repeat(n)
	return s.len
}

// one outermost compiled-run entry at a fixed depth, as crun_scrub_due_test's crun_due_enter_at
@[noinline]
fn cep_enter_at(depth int) int {
	mut pad := [192]u8{}
	pad[depth % 192] = u8(depth)
	if depth > 0 {
		return cep_enter_at(depth - 1) + int(pad[depth % 192])
	}
	crun_outer_enter()
	C.cx_crun_leave()
	return int(pad[0])
}

// entry scrubs over 64 steps of ~128 KB, one entry each, on a thread whose scrub_point due is
// 1 MiB (P3a's cap)
fn cep_paced_thread() u64 {
	floor := gc_set_goal_floor_mb(256)
	h := gc_hold_trigger_mb(192)
	C.cx_crun_count_set(1)
	C.cx_scrub_due_set(cep_mb)
	s0 := C.cx_crun_scrubs()
	mut t := 0
	for _ in 0 .. 64 {
		cep_step(int(128 * cep_kb))
		C.cx_scrub_due_set(cep_mb)
		t += cep_enter_at(4)
	}
	n := C.cx_crun_scrubs() - s0
	gc_release_trigger(h)
	gc_set_goal_floor_mb(floor)
	return n + u64(t & 0)
}

// entry scrubs over 4 steps of 1.1 MiB, one entry each, on a fresh thread (due 64 KB, never set)
fn cep_unpaced_thread() u64 {
	floor := gc_set_goal_floor_mb(256)
	h := gc_hold_trigger_mb(192)
	C.cx_crun_count_set(1)
	t0 := cep_enter_at(4)
	s0 := C.cx_crun_scrubs()
	mut t := t0
	for _ in 0 .. 4 {
		cep_step(int(cep_mb + cep_mb / 10))
		t += cep_enter_at(4)
	}
	n := C.cx_crun_scrubs() - s0
	gc_release_trigger(h)
	gc_set_goal_floor_mb(floor)
	return n + u64(t & 0)
}

fn test_a_paced_thread_scrubs_at_its_outermost_entry_every_two_megabytes() {
	t := spawn cep_paced_thread()
	n := t.wait()
	eprintln('crun_entry_pace: paced 64 x 128 KB entries scrubbed ${n} times')
	assert n <= 5, 'the outermost entry scrubbed ${n} times over 64 x 128 KB steps with scrub_point due 1 MiB (want <= 5: once every 2 MiB)'
}

fn test_an_unpaced_thread_keeps_the_entrys_megabyte() {
	t := spawn cep_unpaced_thread()
	n := t.wait()
	eprintln('crun_entry_pace: unpaced 4 x 1.1 MiB entries scrubbed ${n} times')
	assert n == 4, 'the outermost entry scrubbed ${n} times over 4 x 1.1 MiB steps on an unpaced thread (want 4: the 1 MiB threshold stands)'
}
