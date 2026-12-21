module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync
import time

// store.md §10.1 "A leader gathers before it stages" (cx-platform-store#17),
// for journal appends (cx-private#784 row W1): writers that each append to
// their own stream on their own handle of one store commit through journal
// scopes, whose staged records wait for the group commit as tickets. When
// the last flush covered more than one scope, the next leader flushes only
// once every scope it covered has staged again beside the scopes staged
// while it ran (or the bound passes). Without it the writers split into two
// half batches that alternate — at W=64 a flush covered a median 30 of the
// 64 writers (#784 W1 trace, 03:4x ET 11-06). The bound is fixed long here
// (g_gc_gather_test_ns) so that every writer is back well inside it: the
// rule, not the timing, is tested.

// JgStart — the writers' start line: each writer's first append is flushed
// whenever that writer starts; the rounds the test counts begin once every
// writer has made it (`base` = the flushes so far, read by the last one in)
struct JgStart {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	ms      &MemStore   = unsafe { nil }
	want    int
	arrived int
	base    u64
	open    bool
}

fn (mut s JgStart) arrive() {
	s.mu.@lock()
	s.arrived++
	if s.arrived == s.want {
		// every first append is durable and no writer has staged since:
		// no flush is in flight
		s.base = store_group_commit_flushes(s.ms)
		s.open = true
	}
	s.mu.unlock()
	for {
		s.mu.@lock()
		o := s.open
		s.mu.unlock()
		if o {
			return
		}
		time.sleep(100 * time.microsecond)
	}
}

// JgRun — one writer's appends that answered, and the group commit's flush
// count read right after each of its counted appends returned (`marks`, one
// per round from the start line on)
struct JgRun {
	ok    int
	marks []u64
	at    []u64 // jg_thinker: when each append from round `warm` on was made (sys_mono_now)
}

fn jg_writer(root string, w int, rounds int, start_ms int, mut start JgStart) JgRun {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open ${w}') }
	// a writer may start late (a slow open, a thread scheduled late under
	// load): the test staggers the starts on purpose, as Linux arm64 under 4
	// jobs or beside CPU hogs does (cx-platform-store#82)
	if start_ms > 0 {
		time.sleep(start_ms * time.millisecond)
	}
	mut ok := 0
	mut marks := []u64{}
	for i in 0 .. rounds {
		if i == 1 && start.want > 0 {
			start.arrive()
		}
		ev := (cx.parse('[turn w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:writer-${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
			cx.mk_entry('stream', cx.mk_string('s${w}')),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { continue }
		assert !is_err_value(r), 'append: ${render_canonical(r)}'
		ok++
		if i >= 1 && start.ms != unsafe { nil } {
			// the flush that covered this append has ended; the next one
			// cannot end before this writer stages again, unless the gather's
			// bound (200 ms here) passes without it
			marks << store_group_commit_flushes(start.ms)
		}
	}
	return JgRun{
		ok:    ok
		marks: marks
	}
}

// JgShared — the first flush that covered a counted append of every writer,
// and the most counted appends any writer made after it
struct JgShared {
	flush u64
	left  int
}

// jg_first_shared — from the writers' marks (each list rises: a writer's next
// append is covered by a later flush), the first flush every writer's list
// holds. Before it the rule allows the writers to split: the gather arms only
// after a flush that covered more than one scope (a lone writer never waits),
// so writers released from the start line a little apart — further apart than
// one device flush, as on Linux arm64 where a flush is fast and the threads
// wake late under load — may each flush alone until two of them meet in one
// flush (cx-private#2039). Once one flush covered every writer, the gather
// holds each later round to one flush. none when no flush covered them all.
fn jg_first_shared(marks [][]u64) ?JgShared {
	if marks.len == 0 {
		return none
	}
	for f in marks[0] {
		mut left := 0
		mut all := true
		for m in marks {
			at := m.index(f)
			if at < 0 {
				all = false
				break
			}
			if m.len - 1 - at > left {
				left = m.len - 1 - at
			}
		}
		if all {
			return JgShared{
				flush: f
				left:  left
			}
		}
	}
	return none
}

// the counting itself, on the shapes the runs produced: the Linux arm64 start
// (two writers flushed alone, then one flush per round) and the alternation
// the gather exists to end (two half batches, never one flush for all)
fn test_the_count_starts_at_the_first_flush_every_writer_shared() {
	// writers 0 and 1 each flushed alone (flushes 11, 12), writer 2 with
	// writer 0's second append (13); from 14 on, one flush per round
	chain := [[u64(11), 13, 14, 15, 16], [u64(12), 14, 15, 16, 17],
		[u64(13), 14, 15, 16, 17]]
	s := jg_first_shared(chain) or { panic('the chain shares flush 14') }
	assert s.flush == 14
	assert s.left == 3
	halves := [[u64(1), 3, 5, 7], [u64(1), 3, 5, 7], [u64(2), 4, 6, 8],
		[u64(2), 4, 6, 8]]
	if h := jg_first_shared(halves) {
		assert false, 'two alternating halves never shared a flush, got ${h.flush}'
	}
	if _ := jg_first_shared([][]u64{}) {
		assert false, 'no writers, no shared flush'
	}
}

// jg_stagger_ms — the gap between two writers' first appends: longer than a
// flush, so each late writer's first append is flushed alone
const jg_stagger_ms = 20

fn jg_store(root string) &MemStore {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn test_journal_writers_that_append_in_turns_share_one_flush_per_round() {
	caps_set_all()
	// the one-stage commit's gather (cx-private#2037 P6X: CX_2037_PIPE splits
	// a round on purpose; store_gc_pipe_2037_test grades that)
	os.setenv('CX_2037_PIPE', '0', true)
	defer {
		os.unsetenv('CX_2037_PIPE')
	}
	root := os.join_path(os.temp_dir(), 'cx_jrn_gather_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_gc_gather_test_ns = i64(200 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		os.rmdir_all(root) or {}
	}
	ms := jg_store(root)
	writers := 8
	rounds := 12
	mut start := &JgStart{
		ms:   ms
		want: writers
	}
	mut ts := []thread JgRun{}
	for w in 0 .. writers {
		ts << spawn jg_writer(root, w, rounds, w * jg_stagger_ms, mut start)
	}
	mut ok := 0
	mut marks := [][]u64{}
	for t in ts {
		r := t.wait()
		ok += r.ok
		marks << r.marks
	}
	assert ok == writers * rounds
	// one flush per round once every writer has joined: the first appends
	// flush whenever each writer starts (cx-platform-store#82), and the
	// writers released from the start line may still split until one flush
	// covers them all (a lone flush arms no gather; cx-private#2039: Linux
	// arm64 read red 1 in 3 full store suites after #82's fix). The rounds
	// after that flush are counted, and the writers reach it within the first
	// half of their rounds. Without the gather they alternate between two
	// half batches: no flush covers them all, or two flushes a round follow
	fl := store_group_commit_flushes(ms)
	s := jg_first_shared(marks) or {
		assert false, 'no flush covered every one of ${writers} journal writers in ${rounds - 1} rounds after the start line (flushes ${start.base} before it, ${fl} at the end; marks ${marks}): the writers never shared one flush'
		return
	}
	assert s.left >= rounds / 2, 'the first flush every writer shared was flush ${s.flush}, with only ${s.left} rounds left after it (marks ${marks})'
	after := fl - s.flush
	assert after <= u64(s.left + 1), 'flushes ${after} for the ${s.left} rounds of ${writers} journal writers after the first flush they all shared (flush ${s.flush}; marks ${marks}): the writers did not share one flush per round'
	assert ms.gc_state.durable == ms.gc_staged
}

// a lone journal writer's flush covered one scope: its next append never
// waits for a gather, however long the bound
fn test_a_lone_journal_writer_never_waits_for_a_gather() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_gather_one_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_gc_gather_test_ns = i64(200 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		os.rmdir_all(root) or {}
	}
	n := 20
	sw := time.new_stopwatch()
	mut none_start := &JgStart{}
	assert jg_writer(root, 0, n, 0, mut none_start).ok == n
	// a wait of the bound per append would take n * 200 ms = 4 s
	assert sw.elapsed() < 2 * time.second, 'a lone journal writer took ${sw.elapsed()} for ${n} appends'
}

// jg_thinker — a writer that thinks `think_ms` after each receipt from its
// append `warm` on (0-based; its append 1 is the one the start line releases):
// the flush count read after each counted append, as jg_writer's marks
fn jg_thinker(root string, w int, rounds int, think_ms int, warm int, mut start JgStart) JgRun {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open ${w}') }
	mut ok := 0
	mut marks := []u64{}
	mut at := []u64{}
	for i in 0 .. rounds {
		if i == 1 {
			start.arrive()
		}
		if i >= warm && think_ms > 0 {
			time.sleep(think_ms * time.millisecond)
		}
		ev := (cx.parse('[turn w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		at_map := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:writer-${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
			cx.mk_entry('stream', cx.mk_string('s${w}')),
		])
		if i >= warm {
			at << time.sys_mono_now()
		}
		r := journal_stdlib_builtin('journal-append', [j, ev, at_map]) or { continue }
		assert !is_err_value(r), 'append: ${render_canonical(r)}'
		ok++
		if i >= 1 {
			marks << store_group_commit_flushes(start.ms)
		}
	}
	return JgRun{
		ok:    ok
		marks: marks
		at:    at
	}
}

// cx-private#2037 row W1 at 64 writers: the writers a flush answered come back
// one after the other (they stage through one handle in turn, ~3 ms in all),
// and the gather's quarter ran from the flush's END — it closed the batch at
// 1.2 ms with 38 of the 64 in it nearly every cycle. The quarter runs from the
// last writer back: six writers back 200 ms apart, the last 1 s after the
// flush, share one flush a round under a 700 ms quarter (fixed here, with the
// whole gather bounded at 3 s: the rule, not the device's timing, is tested).
// The quarter from the flush's end alone closes at 700 ms, before the last
// writer's 1,000; the quarter from the last writer back leaves each writer
// 500 ms of scheduling delay past its 200 ms. cx-platform-store#205: at 25 ms
// apart under a 60 ms quarter a merge box at load1 8-12 split the rounds, and
// at 60 / 250 ms half the runs on E-cores alone (taskpolicy -b) did. One split
// round stays split: the next gather waits only for the writers the last
// flush answered.
fn test_the_gather_lasts_while_its_writers_keep_coming_back_2037() {
	caps_set_all()
	// the one-stage commit's gather (cx-private#2037 P6X: CX_2037_PIPE splits
	// a round on purpose; store_gc_pipe_2037_test grades that)
	os.setenv('CX_2037_PIPE', '0', true)
	defer {
		os.unsetenv('CX_2037_PIPE')
	}
	quarter := i64(700 * time.millisecond)
	g_gc_gather_test_ns = quarter
	g_gc_gather_test_total_ns = i64(3000 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		g_gc_gather_test_total_ns = 0
	}
	writers := 6
	// three rounds without thinking after the start line before the writers think
	// (cx-platform-store#205): released at once, they stage one after another, and
	// a leader that answered one writer gathers for one — on E-cores alone
	// (taskpolicy -b) the first rounds split into two cohorts. A round without
	// thinking merges them (the writers queued as a flush ends are waited for);
	// a thinking round would keep them apart.
	warm := 4
	rounds := 12
	// cx-platform-store#205: an episode is read only when its writers came back as
	// the test spaces them — in every round, no two writers' appends (sorted) more
	// than the quarter less 100 ms apart. A writer the box did not schedule for that
	// long splits a round whatever the rule, and one split round stays split (the
	// next gather waits only for the writers the last flush answered): such an
	// episode proves nothing either way, and the test takes another, up to 4.
	// The rule from the flush's end alone splits every episode at its first
	// thinking round, so it never passes.
	mut late := []string{}
	for ep in 0 .. 4 {
		root := os.join_path(os.temp_dir(), 'cx_jrn_gather_back_${os.getpid()}_${ep}')
		os.rmdir_all(root) or {}
		ms := jg_store(root)
		mut start := &JgStart{
			ms:   ms
			want: writers
		}
		mut ts := []thread JgRun{}
		for w in 0 .. writers {
			ts << spawn jg_thinker(root, w, rounds, w * 200, warm, mut start)
		}
		mut ok := 0
		mut marks := [][]u64{}
		mut ats := [][]u64{}
		for t in ts {
			r := t.wait()
			ok += r.ok
			marks << r.marks
			ats << r.at
		}
		fl := store_group_commit_flushes(ms)
		os.rmdir_all(root) or {}
		assert ok == writers * rounds
		mut gap := i64(0)
		for k in 0 .. rounds - warm {
			mut row := []u64{}
			for a in ats {
				if k < a.len {
					row << a[k]
				}
			}
			row.sort()
			for x in 1 .. row.len {
				if i64(row[x] - row[x - 1]) > gap {
					gap = i64(row[x] - row[x - 1])
				}
			}
		}
		if gap >= quarter - i64(100 * time.millisecond) {
			late << '${gap / 1000000} ms'
			continue
		}
		s := jg_first_shared(marks) or {
			assert false, 'no flush covered every one of ${writers} writers after the start line, the widest gap between two writers of a round ${gap / 1000000} ms (marks ${marks})'
			return
		}
		assert s.left >= rounds - warm, 'the first flush every writer shared was flush ${s.flush}, with only ${s.left} rounds left after it (marks ${marks})'
		after := fl - s.flush
		assert after <= u64(s.left + 1), 'flushes ${after} for the ${s.left} rounds of ${writers} writers that come back 200 ms apart (flush ${s.flush} covered them all; the widest gap ${gap / 1000000} ms; marks ${marks}): the gather closed before the last of them was back'
		return
	}
	assert false, 'no episode of 4 had its writers back within 600 ms of each other in every round (widest gaps ${late}): the box is too loaded to read the gather'
}

// a writer that does NOT come back costs the others the quarter, not the whole
// bound: of two writers one flush covered, one stops; the other's next append
// waits a quarter (60 ms here) for it and is flushed
fn test_a_writer_that_does_not_come_back_costs_a_quarter_2037() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_gather_gone_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_gc_gather_test_ns = i64(60 * time.millisecond)
	g_gc_gather_test_total_ns = i64(5000 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		g_gc_gather_test_total_ns = 0
		os.rmdir_all(root) or {}
	}
	ms := jg_store(root)
	mut start := &JgStart{
		ms:   ms
		want: 2
	}
	// two appends each: the second pair is released together by the start line
	// and shares a flush (or each flushed alone, and then no gather is armed)
	a := spawn jg_thinker(root, 0, 2, 0, 2, mut start)
	b := spawn jg_thinker(root, 1, 2, 0, 2, mut start)
	ra := a.wait()
	rb := b.wait()
	assert ra.ok == 2 && rb.ok == 2
	together := ra.marks[0] == rb.marks[0]
	// writer 1 is gone; one more append by writer 0 alone
	sw := time.new_stopwatch()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
	ev := (cx.parse('[turn w="0" i="9"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:writer-0')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string('s0')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
	took := sw.elapsed().milliseconds()
	assert took < 1500, 'the append waited ${took} ms for a writer that was gone: the quarter is 60 ms, the whole bound 5 s'
	if together {
		assert took >= 40, 'the append was flushed after ${took} ms: the gather did not wait its quarter for the writer the last flush covered'
	}
}
