module code

// fold_scrub_deep_step_466_test.v — https://github.com/cx-home/cx-core-code/issues/466:
// a [?reduce] step that parses a 1 MB JSON document runs deeper than anything the thread
// ran before it. The fold's scrub before the next step kept the thread's cached lowest
// touched page (cx_stack_scrub_kept: asked again every 16 scrubs), so it stopped above
// the pages that step had just reached, and a word there went on naming the document the
// step answered: a slot of CRun.exec_node that the next step's path never writes. Which
// word, and whether it lay under the cached page, followed the frame sizes of the build:
// the json-codec program peaked at 21 MB from some profile-guided builds and at 24 MB
// from others, with the fifth collection marking 5 MB or 8 MB. A step that allocated a
// megabyte or more now has its dead stack read afresh; a smaller one keeps the cached
// answer (scrub_ask_test.v holds that count).

fn C.cx_scrub_asks() usize

const fold_deep_frame = 4096

// fold_deep_step writes a pattern into `d` nested frames and answers the lowest address.
@[noinline]
fn fold_deep_step(d int) usize {
	mut a := [fold_deep_frame]u8{}
	for i in 0 .. fold_deep_frame {
		a[i] = u8(0xa5)
	}
	mut low := usize(unsafe { voidptr(&a[0]) })
	if d > 0 {
		below := fold_deep_step(d - 1)
		if below < low {
			low = below
		}
	}
	return low + usize(a[d % fold_deep_frame] & 0)
}

@[noinline]
fn fold_deep_nonzero(low usize, n int) int {
	mut nonzero := 0
	p := unsafe { &u8(voidptr(low)) }
	for k in 0 .. n {
		if unsafe { p[k] } != 0 {
			nonzero++
		}
	}
	return nonzero
}

// [pattern bytes the deep step left, pattern bytes left after the fold's scrub, asks of
// that scrub], for a step that allocated `alloc` bytes, on a thread whose cached answer
// was read before the step.
fn fold_deep_run(alloc u64) []u64 {
	C.cx_stack_scrub(fold_scrub_bytes)
	low := fold_deep_step(30) // 120 KB and more of pattern below this frame
	span := 20 * fold_deep_frame
	left := fold_deep_nonzero(low, span)
	a0 := u64(C.cx_scrub_asks())
	fold_scrub_after_step(fold_alloc_now() - alloc)
	a1 := u64(C.cx_scrub_asks())
	return [u64(left), u64(fold_deep_nonzero(low, span)), a1 - a0]
}

fn test_the_scrub_after_a_large_step_reaches_the_pages_that_step_first_touched() {
	t := spawn fold_deep_run(kid_scrub_min_alloc)
	r := t.wait()
	assert r[0] >= u64(19 * fold_deep_frame), 'the deep step left ${r[0]} B of pattern: the test reads the wrong stack'
	assert r[1] == 0, '${r[1]} B of a 1 MB step\'s dead stack survived the scrub before the next step'
}

fn test_the_scrub_after_a_small_step_keeps_the_cached_answer() {
	if u64(C.cx_stack_touched_below(fold_scrub_bytes)) > u64(fold_scrub_bytes) + 65536 {
		return // mincore cannot say here
	}
	t := spawn fold_deep_run(fold_scrub_min_alloc)
	r := t.wait()
	assert r[2] == 0, 'the scrub after a 256 KB step asked mincore ${r[2]} times (want 0)'
}
