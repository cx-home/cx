module code

import os

// fold_stream_dead_stack_test.v — a streamed fold clears the dead stack under
// its loop once a collection has run (https://github.com/cx-home/cx-core-code/issues/431).
// csv bulk 200k's peak rose 12.9 -> 15.0 MB on the profile-guided pin build:
// `csv:rows` is an [$unfold] stream, so its [?reduce] is reduce_unfold_streamed,
// whose loop makes two calls a row from one frame — the pull and the step — and
// neither call's frames clear what the other left. One word a large allocation
// of the pull left there (the old 4,096-cell backing of an array that grew)
// sat in a slot of invoke_closure_lx's 3.4 KB frame that the step never wrote,
// and the conservative scan kept the backing and ~4,100 dead objects through
// every collection of the fold. Whether a frame writes that slot is layout; the
// test does not depend on it: with a word set, every row's scrub point fills
// the 15 KB of dead stack under the fold loop with the word and counts the
// copies still there (cx_fold_plant_now / cx_fold_plant_check,
// cx_stack_guard.c), at each row where a collection ran since the row before.
// None may be left: a stale word lives for one collection at most.
// CX_FOLD_STREAM_SCRUB=0 turns the collection clause off (read once and kept;
// cx_fold_stream_scrub_reset re-reads it); the control arm reads the copies
// again, so the plant is shown to reach the scrubbed band.

const fold_plant_word = u64(0x5eed_0431_0000_0013)

const fold_stream_prog = '[?def countdown (\$n) [?match \$n [case 0 ()] [else [[\$string [* \$n 7]], [- \$n 1]]]]]\n[?reduce [\$unfold \$countdown 60000] [using [?fn (\$a \$x) [+ \$a 1]]] [init 0]]'

struct FoldPlantRead {
	got     string
	planted u64
	rows    u64
	seen    u64
}

fn fold_plant_run() FoldPlantRead {
	caps_set_all()
	effects_trace_disable()
	n0 := C.cx_fold_plant_count()
	r0 := C.cx_fold_plant_rows()
	s0 := C.cx_fold_plant_seen()
	C.cx_fold_plant_set(fold_plant_word)
	got := eval_code('', fold_stream_prog, 'cx') or { 'ERR ${err.msg()}' }
	C.cx_fold_plant_set(0)
	return FoldPlantRead{
		got:     got.trim_space()
		planted: C.cx_fold_plant_count() - n0
		rows:    C.cx_fold_plant_rows() - r0
		seen:    C.cx_fold_plant_seen() - s0
	}
}

fn test_a_streamed_fold_clears_the_dead_stack_under_its_loop_after_a_collection() {
	os.unsetenv('CX_FOLD_STREAM_SCRUB')
	C.cx_fold_stream_scrub_reset()
	r := fold_plant_run()
	assert r.got == '60000', r.got
	assert r.planted >= 60000, 'the fold did not stream the [\$unfold] source (${r.planted} rows planted)'
	assert r.rows >= 3, 'only ${r.rows} rows came after a collection: the fold did not collect enough to read'
	assert r.seen == 0, '${r.seen} copies of a word left on the dead stack under the fold loop were still there at ${r.rows} rows that followed a collection (https://github.com/cx-home/cx-core-code/issues/431: a slot the step never writes names whatever a copy names)'
}

fn test_the_control_arm_with_the_switch_off_reads_the_planted_copies() {
	os.setenv('CX_FOLD_STREAM_SCRUB', '0', true)
	C.cx_fold_stream_scrub_reset()
	r := fold_plant_run()
	os.unsetenv('CX_FOLD_STREAM_SCRUB')
	C.cx_fold_stream_scrub_reset()
	assert r.got == '60000', r.got
	assert r.rows >= 3, 'only ${r.rows} rows came after a collection'
	assert r.seen > 0, 'with CX_FOLD_STREAM_SCRUB=0 no planted copy was read at ${r.rows} rows after a collection: the plant does not reach the band the scrub clears'
}
