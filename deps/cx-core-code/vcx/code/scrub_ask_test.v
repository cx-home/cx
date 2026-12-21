module code

// scrub_ask_test.v — cx-core-code#385 P2 (design-core385a, issuecomment-7536553021): a
// kept scrub asks mincore again (the question "which stack pages are touched") only when
// a new answer can change what it zeroes. The asking tick counts only a kept scrub whose
// window reaches below the cached lowest touched page, and a cached answer never moves up
// (an ask keeps the lower of the old and new lowest touched page and window floor: a
// touched stack page stays touched). On the issue's bus loop the entry scrubs (16 KB
// windows near the top, 2.5 a publish) made three quarters of the ticks, and each ask
// from such a window overwrote the deep answer with a shallow one, so the next 256 KB
// scrub asked again: mincore was 0.27-0.41 % of the thread with P1.
// stack_scrub_touched_test.v stays the pin that a kept scrub still reaches a newly
// touched page within its asking period.

fn C.cx_scrub_asks() usize

const scrub_ask_small = 16384
const scrub_ask_frame = 4096

// scrub_ask_deep writes a pattern into `d` nested frames of 4 KB.
@[noinline]
fn scrub_ask_deep(d int) usize {
	mut a := [scrub_ask_frame]u8{}
	for i in 0 .. scrub_ask_frame {
		a[i] = u8(0xa5)
	}
	mut low := usize(unsafe { voidptr(&a[0]) })
	if d > 0 {
		below := scrub_ask_deep(d - 1)
		if below < low {
			low = below
		}
	}
	return low + usize(a[d % scrub_ask_frame] & 0)
}

// [asks over 1,000 kept 16 KB scrubs, asks over one kept 256 KB scrub, asks over 64
// kept 256 KB scrubs], on a fresh thread after a 200 KB deep call and one asking scrub
// from the shallow frame.
fn scrub_ask_counts() []u64 {
	low := scrub_ask_deep(50) // 200 KB and more of pattern below this frame
	C.cx_stack_scrub(fold_scrub_bytes)
	a0 := u64(C.cx_scrub_asks())
	for _ in 0 .. 1000 {
		C.cx_stack_scrub_kept(scrub_ask_small)
	}
	a1 := u64(C.cx_scrub_asks())
	C.cx_stack_scrub_kept(fold_scrub_bytes)
	a2 := u64(C.cx_scrub_asks())
	for _ in 0 .. 64 {
		C.cx_stack_scrub_kept(fold_scrub_bytes)
	}
	a3 := u64(C.cx_scrub_asks())
	return [a1 - a0, a2 - a1, a3 - a2, u64(low & 0)]
}

fn test_a_kept_scrub_asks_only_when_a_new_answer_can_change_what_it_zeroes() {
	if u64(C.cx_stack_touched_below(fold_scrub_bytes)) > u64(fold_scrub_bytes) + 65536 {
		return // mincore cannot say here
	}
	t := spawn scrub_ask_counts()
	r := t.wait()
	assert r[0] == 0, '1,000 kept 16 KB scrubs above a 200 KB deep answer asked mincore ${r[0]} times (want 0)'
	assert r[1] == 0, 'one kept 256 KB scrub after them asked ${r[1]} times (want 0: the deep answer stands)'
	assert r[2] <= 5, '64 kept 256 KB scrubs asked ${r[2]} times (want <= 5: one in 16)'
}
