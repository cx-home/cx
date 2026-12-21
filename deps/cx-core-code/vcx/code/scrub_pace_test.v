module code

// scrub_pace_test.v — https://github.com/cx-home/cx-core-code/issues/385: scrub_point's 64 KB
// (scrub_point_min_alloc) is a FLOOR. Its due bytes are the smaller of what this thread
// allocates per collection cycle / 8 and the live heap after the last collection / 16, held
// between 64 KB and 1 MB (cx_scrub_pace). The issue's bus loop (10,000 x 1 KB served publish)
// had its evaluating thread allocate ~40 MB between two collections and scrub 233 KB at every
// 64 KB of it: 6.3 scrubs a publish, ~450 a collection, 2.4-2.7 % of the thread in the memset
// (bar < 1 %), while only the stale slots present at a collection cost memory. P1 (/ 32 of the
// cycle alone) moved with the pacer: on box-p (17 MB live) the cycle ran 16-32 MB from run to
// run, so the due ran 250 KB..1 MB and the scrub share 0.58-1.43 %. P3a's live term holds it
// at 1 MB there whatever the pacer does. A thread that allocates little a cycle (a server's
// handler) keeps today's 64 KB, so scrub_thread_alloc_test (http-json-echo k=28's rule) stays
// as it is.
//
// Each behaviour runs in a fresh thread: the pace's state is per thread.

const sp_kb = u64(1024)
const sp_mb = u64(1024 * 1024)

fn sp_pace(alloc u64, cycles u64, live u64) u64 {
	return C.cx_scrub_pace(alloc, cycles, live, scrub_point_min_alloc, scrub_pace_cap,
		scrub_pace_shift, scrub_pace_live_shift)
}

// The reading, by numbers: no collector.
fn test_the_pace_reading_by_numbers() {
	assert scrub_point_min_alloc == 64 * sp_kb
	assert scrub_pace_cap == sp_mb
	// box-p's bus loop: 17 MB live, a cycle of 30 MB or of 8 MB -> 1 MB either way (P1 read
	// 8 MB a cycle as 250 KB).
	assert sp_pace(30 * sp_mb, 1, 17 * sp_mb) == sp_mb, '30 MB a cycle, 17 MB live: ${sp_pace(30 * sp_mb, 1, 17 * sp_mb)}'
	assert sp_pace(8 * sp_mb, 1, 17 * sp_mb) == sp_mb, '8 MB a cycle, 17 MB live: ${sp_pace(8 * sp_mb, 1, 17 * sp_mb)}'
	assert sp_pace(40 * sp_mb, 1, 64 * sp_mb) == sp_mb, '40 MB a cycle, 64 MB live: ${sp_pace(40 * sp_mb, 1, 64 * sp_mb)}'
	// http-json-echo k=1: 8.6 MB a cycle with 2 MB live -> the live term, 128 KB.
	got8 := sp_pace(8 * sp_mb + 600 * sp_kb, 1, 2 * sp_mb)
	assert got8 == 128 * sp_kb, '8.6 MB a cycle, 2 MB live: ${got8}'
	// The cycle term binds when the live heap is large: 4 MB a cycle, 64 MB live -> 512 KB.
	assert sp_pace(4 * sp_mb, 1, 64 * sp_mb) == 512 * sp_kb, '4 MB a cycle, 64 MB live: ${sp_pace(4 * sp_mb, 1, 64 * sp_mb)}'
	got := sp_pace(8_000_000, 4, 64 * sp_mb) // 2,000,000 B a cycle / 8 = 250,000 B
	assert got >= 250_000 - sp_kb && got <= 250_000 + sp_kb, '8 MB over 4 cycles: ${got}'
	// A server's handler: 300 KB a cycle -> the floor.
	assert sp_pace(300 * sp_kb, 1, 17 * sp_mb) == scrub_point_min_alloc, '300 KB a cycle: ${sp_pace(300 * sp_kb, 1, 17 * sp_mb)}'
	// A thread's first reading counts the cycles since the process began: one that starts at
	// cycle 500 with 3 MB allocated reads the floor.
	assert sp_pace(3 * sp_mb, 500, 64 * sp_mb) == scrub_point_min_alloc
	assert sp_pace(100 * sp_mb, 0, 64 * sp_mb) == scrub_point_min_alloc, 'no cycle reads the floor'
	assert sp_pace(100 * sp_mb, 1, 0) == scrub_point_min_alloc, 'no live count (no collector) reads the floor'
}

fn sp_due_of_a_fresh_thread() u64 {
	return C.cx_scrub_due()
}

fn test_a_fresh_threads_due_is_the_floor() {
	t := spawn sp_due_of_a_fresh_thread()
	assert t.wait() == scrub_point_min_alloc
}

@[noinline]
fn sp_step(n int) int {
	s := 'p'.repeat(n)
	return s.len
}

struct SpHeavy {
	scrubs   int
	due      u64
	collects u64
}

// A thread that allocates tens of MB a collection cycle over a live heap of 24 MB (held, as the
// bus loop's 17-41 MB). The collector's goal is floored at 256 MB
// for the test (gc_set_goal_floor_mb, which floors a minor's trigger too; cleared after), so the
// only collections are the two this thread forces, 40 MB apart: its reading is 40 MB a cycle over 24 MB live ->
// the 1 MB cap. The test process's own pacing (8 MB headroom) collected every ~5 MB here, 21
// times in the loop with only gc_hold_trigger_mb (kept here too). Then 1,000 steps of ~100 KB, each followed by
// scrub_point.
@[noinline]
fn sp_heavy_thread() SpHeavy {
	floor := gc_set_goal_floor_mb(256)
	held := []u8{len: int(24 * sp_mb), init: 1}
	gc_collect()
	mut h := gc_hold_trigger_mb(192)
	scrub_point()
	for _ in 0 .. 400 {
		sp_step(100 * 1024)
		scrub_point()
	}
	gc_collect()
	gc_release_trigger(h)
	h = gc_hold_trigger_mb(192)
	sp_step(100 * 1024)
	scrub_point() // sees the new cycle: the reading
	due := C.cx_scrub_due()
	c0 := gc_cycles()
	mut scrubs := 0
	for _ in 0 .. 1000 {
		sp_step(100 * 1024)
		before := C.cx_scrub_mark()
		scrub_point()
		if C.cx_scrub_mark() != before {
			scrubs++
		}
	}
	collects := gc_cycles() - c0
	gc_release_trigger(h)
	gc_set_goal_floor_mb(floor)
	assert held[held.len - 1] == 1
	return SpHeavy{
		scrubs:   scrubs
		due:      due
		collects: collects
	}
}

fn test_a_thread_that_allocates_tens_of_mb_a_cycle_scrubs_about_once_a_megabyte() {
	t := spawn sp_heavy_thread()
	r := t.wait()
	assert r.due >= 512 * sp_kb, 'after 40 MB in one cycle the due read ${r.due} B (${r.scrubs} scrubs, ${r.collects} collections in the loop)'
	assert r.scrubs <= 150, '1,000 steps of ~100 KB scrubbed ${r.scrubs} times (due ${r.due} B, ${r.collects} collections in the loop); at 64 KB every step scrubs'
}

// A thread that allocates little a cycle (a server's handler; the collector runs every ~1 MB of
// it): every step of ~80 KB brings scrub_point's scrub, as at the 64 KB floor before.
@[noinline]
fn sp_light_thread() int {
	mut missed := 0
	for i in 0 .. 60 {
		if i % 12 == 0 {
			gc_collect()
		}
		sp_step(80 * 1024)
		before := C.cx_scrub_mark()
		scrub_point()
		if C.cx_scrub_mark() == before {
			missed++
		}
	}
	return missed
}

fn test_a_thread_that_allocates_little_a_cycle_scrubs_at_every_64_kb() {
	t := spawn sp_light_thread()
	missed := t.wait()
	assert missed == 0, '${missed} of 60 steps of ~80 KB brought no scrub'
}

// The cap: at a due of 1 MB, one step of 1 MB or more brings the scrub.
@[noinline]
fn sp_cap_thread() bool {
	sp_step(80 * 1024)
	scrub_point() // the thread's first scrub: it settles the mark and takes its first reading
	C.cx_scrub_due_set(scrub_pace_cap)
	sp_step(1024)
	scrub_point()
	before := C.cx_scrub_mark()
	assert C.cx_scrub_due() == scrub_pace_cap
	sp_step(int(sp_mb + 64 * sp_kb))
	scrub_point()
	return C.cx_scrub_mark() != before
}

fn test_one_step_of_a_megabyte_brings_the_scrub_at_the_cap() {
	t := spawn sp_cap_thread()
	assert t.wait(), 'a step of 1 MB brought no scrub at a due of 1 MB'
}
