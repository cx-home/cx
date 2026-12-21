module store

import code { caps_set_all }
import cx
import os
import time

// store.md §10.1 "A leader gathers before it stages" (cx-platform-store#17):
// when the last flush answered more than one put, the next leader takes the
// queue only once every put that flush answered has queued again beside the
// puts queued when it ended (or the bound passes). Writers that commit in
// turns then share one flush per round instead of alternating between two
// half batches. The bound is fixed long here (g_gc_gather_test_ns) so that
// every writer is back well inside it: the rule, not the timing, is tested.
fn test_writers_that_commit_in_turns_share_one_flush_per_round() {
	caps_set_all()
	// the one-stage commit's gather (cx-private#2037 P6X: CX_2037_PIPE splits
	// a round on purpose; store_gc_pipe_2037_test grades that)
	os.setenv('CX_2037_PIPE', '0', true)
	defer {
		os.unsetenv('CX_2037_PIPE')
	}
	root := os.join_path(os.temp_dir(), 'cx_store_gather_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_gc_gather_test_ns = i64(200 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		os.rmdir_all(root) or {}
	}
	writers := 8
	rounds := 12
	mut hs := []cx.Node{}
	for _ in 0 .. writers {
		hs << store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
			panic('open')
		}
	}
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn gather_writer(hs[w], w, rounds)
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * rounds
	id := store_handle_of(hs[0]) or { panic('handle') }
	ms := store_lookup(id) or { panic('store') }
	fl := store_group_commit_flushes(ms)
	// one flush per round once every writer has joined (the first put may
	// lead alone, the rest join the next flush): without the gather the
	// writers alternate between two half batches, about two flushes a round
	assert fl <= u64(rounds + 3), 'flushes ${fl} for ${rounds} rounds of ${writers} writers: the writers did not share one flush per round'
	assert ms.gc_state.durable == ms.gc_staged
	l := store_stdlib_builtin('store-list-docs', [hs[0]]) or { panic('list') }
	assert l.element().items.len == writers * rounds
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

// a lone writer's flush answered one put: the next put never waits for a
// gather, however long the bound
fn test_a_lone_writer_never_waits_for_a_gather() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_gather_one_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_gc_gather_test_ns = i64(200 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	puts := 20
	sw := time.new_stopwatch()
	assert gather_writer(h, 0, puts) == puts
	// a wait of the bound per put would take puts * 200 ms = 4 s
	assert sw.elapsed() < 2 * time.second, 'a lone writer took ${sw.elapsed()} for ${puts} puts'
	store_stdlib_builtin('store-close', [h]) or {}
}

fn gather_writer(h cx.Node, w int, n int) int {
	mut ok := 0
	for i in 0 .. n {
		d := cx.parse('[turn w="${w}" i="${i}"]') or { return ok }
		r := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { continue }
		if !(r.is_element() && r.element().name == 'err') {
			ok++
		}
	}
	return ok
}

// cx-platform-store#17: a gathering leader is woken by the put that makes its
// batch whole, not by a 50 us poll. Writers that think between commits (here
// 2-8 ms) used to cost the leader a nap per poll while it waited for them —
// ~100 a flush — and each batch staged only on the poll after its last
// writer queued (macOS rounds a 50 us sleep up). Now the leader sleeps once
// and the last writer's queueing wakes it.
fn test_a_gathering_leader_is_woken_by_the_last_writer_not_a_poll() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_gather_wake_${os.getpid()}')
	os.rmdir_all(root) or {}
	g_gc_gather_test_ns = i64(200 * time.millisecond)
	defer {
		g_gc_gather_test_ns = 0
		os.rmdir_all(root) or {}
	}
	writers := 4
	rounds := 8
	mut hs := []cx.Node{}
	for _ in 0 .. writers {
		hs << store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
			panic('open')
		}
	}
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn gather_thinking_writer(hs[w], w, rounds)
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * rounds
	id := store_handle_of(hs[0]) or { panic('handle') }
	ms := store_lookup(id) or { panic('store') }
	fl := store_group_commit_flushes(ms)
	naps := ms.gc_state.gather_naps
	// a gather sleeps once and is woken; a spurious wake or a writer that
	// queues just before the leader sleeps can add one
	assert naps <= 3 * fl, 'the gathering leaders napped ${naps} times over ${fl} flushes: they polled for the writers instead of being woken by the last one'
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

// gather_thinking_writer puts n docs, thinking 2 + 2w ms after each commit (the last writer is back ~6 ms after the first)
fn gather_thinking_writer(h cx.Node, w int, n int) int {
	mut ok := 0
	for i in 0 .. n {
		d := cx.parse('[thought w="${w}" i="${i}"]') or { return ok }
		r := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { continue }
		if !(r.is_element() && r.element().name == 'err') {
			ok++
		}
		time.sleep(time.Duration(2 + 2 * w) * time.millisecond)
	}
	return ok
}
