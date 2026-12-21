module store

import code { caps_set_all, render_canonical }
import cx
import os
import time

// cx-platform-store#17, store.md §10.1 "A group commit stages its batch under
// one op-lock hold": writers sharing a store queue their put-docs on the
// group commit and take no lock themselves; the leader stages every queued
// put under one hold, in queue order, flushes them once and answers each one
// (a refusal without staging anything); a put queued while a flush is under
// way leads the next batch when it ends.

fn gcb_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_gcb_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn gcb_open(root string, n int) []cx.Node {
	mut hs := []cx.Node{}
	for _ in 0 .. n {
		hs << store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
			panic('open')
		}
	}
	return hs
}

fn gcb_store(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

// gcb_put — one put-doc through the guarded entry; its receipt, or the
// rendered refusal, or 'none'.
fn gcb_put(h cx.Node, src string) string {
	d := cx.parse(src) or { return 'parse: ${err}' }
	r := store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { return 'none' }
	if r.is_element() && r.element().name == 'err' {
		return 'refused ' + render_canonical(r)
	}
	return r.str()
}

fn gcb_queued(g &GroupCommit) int {
	mut gg := unsafe { g }
	gg.mu.@lock()
	n := gg.queue.len
	gg.mu.unlock()
	return n
}

// gcb_wait_queued waits (bounded) until `n` puts wait on the queue.
fn gcb_wait_queued(g &GroupCommit, n int) {
	for _ in 0 .. 5000 {
		if gcb_queued(g) == n {
			return
		}
		time.sleep(2 * time.millisecond)
	}
	assert false, 'the queue never held ${n} puts (holds ${gcb_queued(g)})'
}

fn gcb_lead(h cx.Node) {
	mut ms := gcb_store(h)
	mut g := ms.gc_state
	store_gc_lead(mut ms, mut g, unsafe { nil })
}

fn gcb_docs(h cx.Node) int {
	l := store_stdlib_builtin('store-list-docs', [h]) or { panic('list') }
	return l.element().items.len
}

fn test_queued_puts_take_no_lock_and_one_batch_stages_and_flushes_them_once() {
	caps_set_all()
	root := gcb_root('one')
	defer {
		os.rmdir_all(root) or {}
	}
	hs := gcb_open(root, 4)
	seed := gcb_put(hs[0], '[seed n=0]')
	assert !seed.starts_with('refused') && seed != 'none', seed
	mut ms := gcb_store(hs[0])
	mut g := ms.gc_state
	assert g != unsafe { nil }, 'a shared store put-doc goes through the group commit'
	staged0 := ms.gc_staged
	flushes0 := g.flushes
	// a flush is under way (this thread plays its leader): the puts queue
	g.mu.@lock()
	g.flushing = true
	g.mu.unlock()
	mut ts := []thread string{}
	for w in 0 .. 3 {
		ts << spawn gcb_put(hs[w], '[like w="${w}" post="p-1"]')
	}
	// a document carrying an [err] is refused (CXER0275) and stages nothing
	ts << spawn gcb_put(hs[3], '[like w="3" [err code="cx-err:CXER0001" message="m"]]')
	gcb_wait_queued(g, 4)
	assert ms.gc_staged == staged0, 'a queued put staged before its batch was led'
	assert ms.lock_depth == 0, 'a queued put holds the op-lock'
	assert g.flushes == flushes0
	store_gc_lead(mut ms, mut g, unsafe { nil })
	mut got := []string{}
	for t in ts {
		got << t.wait()
	}
	for i in 0 .. 3 {
		assert !got[i].starts_with('refused') && got[i] != 'none', 'put ${i}: ${got[i]}'
	}
	assert got[3].starts_with('refused') && got[3].contains('CXER0275'), got[3]
	assert ms.gc_staged == staged0 + 3, 'the batch staged ${ms.gc_staged - staged0} puts, want its 3 accepted ones'
	assert g.flushes == flushes0 + 1, 'the batch flushed ${g.flushes - flushes0} times, want once'
	assert g.durable == ms.gc_staged
	assert !g.flushing && gcb_queued(g) == 0
	assert gcb_docs(hs[0]) == 4
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
	h2 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or {
		panic('reopen')
	}
	assert gcb_docs(h2) == 4, 'the batch reads back after a reopen'
	store_stdlib_builtin('store-close', [h2]) or {}
}

fn test_a_put_queued_while_a_batch_flushes_leads_the_next_batch() {
	caps_set_all()
	root := gcb_root('next')
	defer {
		os.rmdir_all(root) or {}
	}
	hs := gcb_open(root, 3)
	gcb_put(hs[0], '[seed n=0]')
	mut ms := gcb_store(hs[0])
	mut g := ms.gc_state
	flushes0 := g.flushes
	g.mu.@lock()
	g.flushing = true
	g.mu.unlock()
	ta := spawn gcb_put(hs[0], '[like w="a"]')
	gcb_wait_queued(g, 1)
	// the op-lock is held elsewhere: the leader takes A's batch and waits for it
	store_lock_enter(mut ms)
	tl := spawn gcb_lead(hs[2])
	gcb_wait_queued(g, 0)
	tb := spawn gcb_put(hs[1], '[like w="b"]')
	gcb_wait_queued(g, 1)
	store_lock_exit(mut ms)
	tl.wait()
	a := ta.wait()
	b := tb.wait()
	assert !a.starts_with('refused') && a != 'none', a
	assert !b.starts_with('refused') && b != 'none', b
	assert g.flushes == flushes0 + 2, 'want A\'s batch and then B leading its own: ${g.flushes - flushes0} flushes'
	assert !g.flushing && gcb_queued(g) == 0
	assert g.durable == ms.gc_staged
	assert gcb_docs(hs[0]) == 3
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

// many writers, no test-held flush: every put is answered once with its own
// receipt, every flush covered a batch, and nothing is left queued.
fn test_writers_racing_on_one_store_are_each_answered_once() {
	caps_set_all()
	root := gcb_root('race')
	defer {
		os.rmdir_all(root) or {}
	}
	writers := 16
	per := 40
	hs := gcb_open(root, writers)
	mut ts := []thread []string{}
	for w in 0 .. writers {
		ts << spawn gcb_writer(hs[w], w, per)
	}
	mut keys := map[string]bool{}
	for t in ts {
		for k in t.wait() {
			assert !k.starts_with('refused') && k != 'none', k
			keys[k] = true
		}
	}
	assert keys.len == writers * per, 'distinct receipts ${keys.len}, want ${writers * per}'
	ms := gcb_store(hs[0])
	g := ms.gc_state
	assert g.flushes > 0 && g.flushes <= u64(writers * per)
	assert g.durable == ms.gc_staged && !g.flushing && gcb_queued(g) == 0
	assert gcb_docs(hs[0]) == writers * per
	for h in hs {
		store_stdlib_builtin('store-close', [h]) or {}
	}
}

fn gcb_writer(h cx.Node, w int, per int) []string {
	mut out := []string{}
	for i in 0 .. per {
		out << gcb_put(h, '[like w="${w}" i="${i}"]')
	}
	return out
}
