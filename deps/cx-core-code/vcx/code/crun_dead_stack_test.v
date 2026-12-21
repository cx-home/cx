module code

import os

// crun_dead_stack_test.v — the outermost compiled run starts on scrubbed dead
// stack (cx-core-code#286). prof_gc_trigger_live_heap_test.v read a dropped
// 12 MB answer kept through a collection under load; a -d vgc_rootdiag build on
// box-p (box-p-vr286r) named the root each time: one word in the OUTER
// CRun.exec_node frame (fp_off 440-457, the .free arm's slots) that the call
// never writes, a start-up / parse / compile leftover written after the
// program-level scrub (2 of 108 loaded runs: whether a leftover lands on the
// answer is luck). This test plants the leftover by construction: with a word
// set, every outermost compiled run's entry fills the 15 KB of dead stack
// under it with the word and then counts the copies still there for the run's
// frames to open on (cx_crun_plant_now / cx_crun_plant_check, cx_stack_guard.c).
// None may be left. Red before the entry scrubbed its dead stack: every copy.

const crun_plant_word = u64(0x5eed_0286_0000_0011)

fn test_the_outermost_compiled_run_starts_on_scrubbed_dead_stack() {
	if compiled_off_skip(@FN) {
		return
	}
	caps_set_all()
	effects_trace_disable()
	n0 := C.cx_crun_plant_count()
	s0 := C.cx_crun_plant_seen()
	C.cx_crun_plant_set(crun_plant_word)
	prog := '[?def build (\$n) [\$count [?for-array [in \$i [\$range 1 \$n]] [yield [\$i, \$i]]]]] [\$build 1000]'
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	C.cx_crun_plant_set(0)
	assert got.trim_space() == '1000', got
	planted := C.cx_crun_plant_count() - n0
	seen := C.cx_crun_plant_seen() - s0
	assert planted >= 1, 'no outermost compiled run opened (the def did not run compiled)'
	assert seen == 0, '${seen} copies of a word left on the dead stack under ${planted} outermost compiled run entries were still there when the run opened its frames on it (cx-core-code#286: a run\'s unwritten slot names whatever a copy names)'
}

// cx-core-code#296: the entry scrub is paid once per need, not once per step.
// A walker loop whose step is a compiled closure with an effect (sql-roundtrips'
// SELECT step `[?fn ($acc $i) [+ $acc [cast [$first [$sql-query …]/row/score] :int]]]`;
// here an [$io-tell] on an open handle, as compiled_plain_shadow_test.v) opens an
// outermost compiled run at every step, at the same stack position. Every frame
// under it is the previous step's, and a step that allocates a few bytes names
// little: the scrub_point standard (due after 64 KB of this thread's allocation
// or a collection since its last scrub) applies, and a new stack position
// scrubs at once. 1,000 such steps paid 1,000 16 KB scrubs (sql-roundtrips k=1:
// +55 % CPU on box-2, cx-private#2040's time clause).
fn test_a_walker_loop_of_small_compiled_steps_scrubs_once_per_need() {
	if compiled_off_skip(@FN) {
		return
	}
	caps_set_all()
	effects_trace_disable()
	p := os.join_path(os.temp_dir(), 'crun296-${os.getpid()}.txt')
	os.write_file(p, 'abc\n') or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?def sel impure (\$path \$last)\n  [?let [= \$h [\$io:open \$path \"r\"]]\n    [?reduce [\$range 1 \$last] [using [?fn (\$acc \$i) [+ \$acc \$i [\$io-tell \$h]]]] [init 0]]]]\n[\$sel '${p}' 1000]"
	C.cx_crun_count_set(1)
	e0 := C.cx_crun_outer()
	s0 := C.cx_crun_scrubs()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	entries := C.cx_crun_outer() - e0
	scrubs := C.cx_crun_scrubs() - s0
	C.cx_crun_count_set(0)
	assert got.trim_space() == '500500', got
	assert entries >= 1000, 'the step did not run compiled at each step (${entries} outermost entries)'
	assert scrubs <= entries / 20, '${scrubs} entry scrubs for ${entries} outermost compiled runs of a step that allocates a few bytes (cx-core-code#296)'
}

// cx-core-code#296, the residual: a step that allocates about a kilobyte (a
// sql-roundtrips step's row and key text: ~500 B a step) still brought the
// re-entry scrub due every 64 KB of the thread's allocation — one 16 KB scrub
// per ~130 steps, 3,021 scrubs for 100,000 statements against 1,504 before the
// entry scrub existed, and the k=1 row 5.5 % behind the pre-scrub build (box-1
// x3). At the same position every frame under the entry is the previous step's,
// so a stale slot there names the last step's values; what the re-entry scrub
// is for is a deep step's leftover, and a collection since the last scrub (the
// moment a leftover is read) brings it due, as does a megabyte of the thread's
// own allocation. Counted, not timed, against that rule itself: 4,000 steps of
// ~4 KB (15 MB) pay at most one scrub per collection and one per megabyte
// (box-p 11-21: 15 collections, 25 scrubs; 64 KB's standard paid 225). A box's
// collection count moves the bound with it, never past 64 KB's.
fn test_a_walker_loop_of_kilobyte_steps_scrubs_per_collection_not_per_64kb() {
	if compiled_off_skip(@FN) {
		return
	}
	caps_set_all()
	effects_trace_disable()
	p := os.join_path(os.temp_dir(), 'crun296k-${os.getpid()}.txt')
	os.write_file(p, 'abc\n') or { panic(err) }
	defer {
		os.rm(p) or {}
	}
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?def sel impure (\$path \$last)\n  [?let [= \$h [\$io:open \$path \"r\"]]\n    [?reduce [\$range 1 \$last] [using [?fn (\$acc \$i) [+ \$acc [\$count [?for-array [in \$j [\$range 1 48]] [yield [\$string [+ \$i \$j]]]]] [\$io-tell \$h]]]] [init 0]]]]\n[\$sel '${p}' 4000]"
	C.cx_crun_count_set(1)
	e0 := C.cx_crun_outer()
	s0 := C.cx_crun_scrubs()
	a0 := gc_thread_allocated()
	g0 := gc_cycles()
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	alloc := gc_thread_allocated() - a0
	cycles := gc_cycles() - g0
	entries := C.cx_crun_outer() - e0
	scrubs := C.cx_crun_scrubs() - s0
	C.cx_crun_count_set(0)
	assert got.trim_space() == '192000', got
	assert entries >= 4000, 'the step did not run compiled at each step (${entries} outermost entries)'
	assert alloc >= u64(entries) * 512, 'the step allocated ${alloc} B over ${entries} entries: under 512 B a step, not the kilobyte step this test needs'
	// the rule's own count: one per collection, one per megabyte, the first entry
	due := u64(cycles) + alloc / u64(1024 * 1024) + 1
	assert due < alloc / u64(64 * 1024), 'the run collected ${cycles} times over ${alloc} B: no room between the rule and 64 KB\'s standard'
	assert scrubs <= due, '${scrubs} entry scrubs for ${entries} outermost compiled runs of a ~${alloc / u64(entries)} B step, ${cycles} collections: over one per collection and one per megabyte (${due}; cx-core-code#296: one per 64 KB of allocation was 5.5 % of sql-roundtrips k=1)'
}
