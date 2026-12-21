module code

import cx
import time

// native_note_race_test.v — cx-core-code#287: cli_umbrella_test.v's
// test_cx_par_workers_cold_run_peaks_as_its_warm_run_does died with signal 11
// in native_note under par_map_pool_worker (box-2 d2-sr154c, 11-19; the cold
// run under CX_NATIVE_TRACE=1). native_note published a def's noted answer
// shape (native.rhint) outside g_native_mu and then read the field back for
// its trace line. Generation writes the same field under the lock: a held
// call's signing (native_gen_at) sets it to each shape it tries — nil first
// for a def with no noted answer — and puts the one it found back at the
// end; a bail's forget (native_disk_seed_forget) sets it to nil. A [par]
// worker noting while another signed read nil back (native_ty_seed(nil):
// the segfault), and without the trace its note was lost under the
// signing's put-back. The note publishes under the lock and traces the shape
// it noted.

fn test_a_note_publishes_under_the_lock_and_survives_a_signing_in_flight() {
	mut cd := &CompiledDef{}
	g_native_note_pause_ms = 200
	defer {
		g_native_note_pause_ms = 0
	}
	th := spawn native_note(cd, cx.mk_int(7))
	// the note has read its shape and pauses before publishing it; a held
	// call signs meanwhile, as native_gen_at does: under the lock, the field
	// set to each shape tried (nil first: no noted answer) and the one it
	// found put back when it is done
	time.sleep(60 * time.millisecond)
	mut mu := native_mu()
	mu.lock()
	rh0 := cd.native.rhint
	cd.native.rhint = unsafe { nil }
	time.sleep(400 * time.millisecond)
	cd.native.rhint = rh0
	mu.unlock()
	th.wait()
	assert cd.native.rtried, 'the note ran'
	assert !isnil(cd.native.rhint), 'the noted answer survives a signing in flight: a note published outside g_native_mu is lost when the signing puts its field back (and its trace read nil: the signal 11 in cli_umbrella_test.v, cx-core-code#287)'
	assert cd.native.rhint.k == .i64_, 'the noted shape is the answer\'s'
}

// https://github.com/cx-home/cx-private/issues/2052 (the --native-only build
// race): native_note set rtried under the lock and published rhint only after
// it had read the answer's shape. A second [par] worker whose run of the same
// def ended in that window read rtried, returned at once, and signed the def
// (native_train_sign) with no noted answer: gen_self_call refused the
// recursive def for good — 'refused at self call tree: no noted answer', no
// executable written (binary-trees' bt build, 1 of 10 on core main 0db52887,
// 2 of 10 with its [par] map on native workers). A note that returns leaves
// the def's answer published (or its no-shape mark): rtried and rhint are set
// together, under the lock.
fn test_a_second_note_returns_only_once_the_first_shape_is_published() {
	mut cd := &CompiledDef{}
	g_native_note_pause_ms = 200
	defer {
		g_native_note_pause_ms = 0
	}
	th := spawn native_note(cd, cx.mk_int(7))
	// the first worker's note has read its shape and pauses before publishing
	time.sleep(60 * time.millisecond)
	// a second worker's run of the def ends: its note returns, and its
	// signing reads the noted answer under the lock, as native_unit_of does
	native_note(cd, cx.mk_int(7))
	mut mu := native_mu()
	mu.lock()
	tried := cd.native.rtried
	rh := cd.native.rhint
	mu.unlock()
	th.wait()
	assert tried, 'the note ran'
	assert !isnil(rh), 'a note that returned left the noted answer published: the second worker signed the def with self_rt nil (refused at self call: no noted answer)'
	assert rh.k == .i64_, 'the noted shape is the answer\'s'
}

// https://github.com/cx-home/cx-core-code/issues/311 (the second cause): the
// training run signed a def only at a run that read the def's run count at 1
// (native_train_sign). [par] workers finishing the def's first runs together
// each read the count past 1 — binary-trees' four depth lines ending their
// first tree call at once — and none signed it: the image carried no seed
// for tree/1, and OUT refused its self call at its first call ('refused at
// self call tree: no noted answer', no executable written; box-2 11-27, the
// race harness on the fixed note: 1 of 3 builds, 3 of 6 under trace). The
// first run that finishes tries the signing, once, whatever the count reads.
fn test_the_first_finished_run_signs_once_whatever_the_run_count_reads() {
	mut cd := &CompiledDef{}
	cd.runs = 3
	assert native_train_sign_first(cd), 'the first run to finish tries the signing although concurrent runs left the count at 3'
	assert !native_train_sign_first(cd), 'the signing is tried once'
	mut cb := &CompiledDef{}
	cb.runs = 1
	cb.bails = 1
	assert !native_train_sign_first(cb), 'a def that bailed is not signed'
}

// https://github.com/cx-home/cx-core-code/issues/311 (the third window): a
// run that ends without a note of its own can still try the def's signing —
// exec_call_d_nested signs after exec_call_d_any answered, which notes only
// on the compiled run's own path — and a recursive def signed before any of
// its runs noted an answer is refused at its own self call ('refused at self
// call tree: no noted answer', box-2 11-27 trace: the bad builds' FIRST line,
// before any 'note nparam 1'). native_unit_of then set state 3 for good, the
// image carried no tree/1 seed, and OUT wrote no executable (12 of 20 builds
// on native-2052c/ready 2d4296e3). That refusal waits for the note: the def
// stays unsigned and its signing is tried again (tsign cleared); any other
// refusal, or this one once an answer is noted, is for good.
fn test_a_self_call_refused_for_want_of_a_note_waits_for_the_note() {
	mut cd := &CompiledDef{
		sname:  'tree'
		nparam: 1
	}
	cd.native.tsign = 1
	assert native_refusal_waits(mut cd, 'self call tree: no noted answer'), 'no answer noted yet: the refusal waits'
	assert native_state(cd) == 0, 'the def stays unsigned (state 0), not refused for good (3)'
	assert cd.native.tsign == 0, 'the training run tries its signing again at the next finished run'
	cd.native.rhint = nty(.i64_)
	assert !native_refusal_waits(mut cd, 'self call tree: no noted answer'), 'an answer is noted: the refusal is for good'
	mut ce := &CompiledDef{
		sname: 'tree'
	}
	assert !native_refusal_waits(mut ce, 'a catching form beside an effect call (cx-private#2047)'), 'another refusal is for good'
}
