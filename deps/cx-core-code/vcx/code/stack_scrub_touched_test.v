module code

// stack_scrub_touched_test.v — cx-core-code#145 (fannkuch-redux 12, the rss row): the
// evaluator's dead-stack scrub (cx_stack_scrub; cx-private#1869, #1924) zeroed a fixed
// 256 KB below the caller's frame. A stack page the thread never reached is zero already
// and holds no slot, and writing zeros to it makes it resident: a thread that evaluates
// 20 KB deep paid 256 KB of resident stack for its first scrub — fannkuch-redux's
// evaluating thread and its four [par] workers 1.2 MB of an 11 MB process (vmmap: 272 KB
// dirty a thread, all zeros below the live 14-34 KB). The scrub zeroes only the pages
// the thread has touched (mincore), from the lowest one up.

const scrub_touched_frame = 4096

// scrub_touched_deep writes a pattern into `d` nested frames and returns the lowest
// address it wrote.
@[noinline]
fn scrub_touched_deep(d int) usize {
	mut a := [scrub_touched_frame]u8{}
	for i in 0 .. scrub_touched_frame {
		a[i] = u8(0xa5)
	}
	mut low := usize(unsafe { voidptr(&a[0]) })
	if d > 0 {
		below := scrub_touched_deep(d - 1)
		if below < low {
			low = below
		}
	}
	return low + usize(a[d % scrub_touched_frame] & 0)
}

@[noinline]
fn scrub_touched_nonzero(low usize, n int) int {
	mut nonzero := 0
	p := unsafe { &u8(voidptr(low)) }
	for k in 0 .. n {
		if unsafe { p[k] } != 0 {
			nonzero++
		}
	}
	return nonzero
}

// On a new thread: [touched below before, touched below after one scrub].
fn scrub_touched_fresh() []u64 {
	before := u64(C.cx_stack_touched_below(fold_scrub_bytes))
	C.cx_stack_scrub(fold_scrub_bytes)
	after := u64(C.cx_stack_touched_below(fold_scrub_bytes))
	return [before, after]
}

fn test_a_scrub_makes_no_untouched_stack_page_resident() {
	if u64(C.cx_stack_touched_below(fold_scrub_bytes)) > u64(fold_scrub_bytes) + 65536 {
		return // mincore cannot say here
	}
	t := spawn scrub_touched_fresh()
	r := t.wait()
	// two pages of slack: the scrub's own frames, and the page that takes memset's frame
	// when the caller sits at its page's floor
	assert r[1] <= r[0] + 2 * 16384, 'a scrub on a thread ${r[0]} B deep left ${r[1]} B of its stack touched'
}

// [nonzero bytes the deep call left, nonzero after one asking scrub, bytes that scrub zeroed]
fn scrub_touched_after_deep(kept bool) []u64 {
	// a shallow scrub first: the thread's answer is "nothing below"
	C.cx_stack_scrub(fold_scrub_bytes)
	C.cx_stack_scrub_kept(fold_scrub_bytes)
	low := scrub_touched_deep(30) // 120 KB and more of pattern below this frame
	span := 20 * scrub_touched_frame
	left := scrub_touched_nonzero(low, span)
	mut rounds := u64(0)
	if kept {
		for scrub_touched_nonzero(low, span) != 0 && rounds < 64 {
			C.cx_stack_scrub_kept(fold_scrub_bytes)
			rounds++
		}
	} else {
		C.cx_stack_scrub(fold_scrub_bytes)
		rounds = 1
	}
	return [u64(left), u64(scrub_touched_nonzero(low, span)), u64(C.cx_stack_scrub_last()), rounds]
}

fn test_a_scrub_zeroes_the_dead_stack_a_deep_call_wrote() {
	t := spawn scrub_touched_after_deep(false)
	r := t.wait()
	assert r[0] >= u64(19 * scrub_touched_frame), 'the deep call left ${r[0]} B of pattern: the test reads the wrong stack'
	assert r[1] == 0, '${r[1]} B of a deep call pattern survived a scrub'
	assert r[2] >= u64(30 * scrub_touched_frame), 'the scrub zeroed ${r[2]} B under a 120 KB call'
}

fn test_a_kept_scrub_reaches_a_newly_touched_page_within_its_asking_period() {
	t := spawn scrub_touched_after_deep(true)
	r := t.wait()
	assert r[0] >= u64(19 * scrub_touched_frame)
	assert r[1] == 0, '${r[1]} B of a deep call pattern survived ${r[3]} kept scrubs'
	assert r[3] <= 16, 'a kept scrub took ${r[3]} rounds to reach a newly touched page'
}
