@[has_globals]
module store

import cx
import sync
import sync.stdatomic

// ── cx-platform-store#99: the put-docs call's allocation census ─────────────
// A put-docs call hands the collector about 6.2 KB of collected memory a
// document (the design on cx-platform-store#99), from the calling thread and
// from the workers the call starts. These counters say which phase allocated
// it, always on: the bytes of collected memory each phase allocated, summed
// over every call and worker since the process started (monotone; a reader
// takes a baseline and subtracts, as with gc_total_allocated).
//
//   prep     each document's canonical text, address and parse
//            (store_put_docs_preps: the caller's range and the workers')
//   cold     the batch's cold-stack reads (store_put_docs_cold_read)
//   stage    the rest of the call on the calling thread: validation, the
//            staging and alias loops, the object graphs, the call's lists
//   commit   the release's commit: parts (and their writer), the refs level,
//            the manifest, the adopt
//   merge    level merges: the commit's own, the jobs on workers (refs and
//            lineage levels)
//   lineage  the lineage drain, seal and sweep, on the caller or a worker
//
// A worker range reads gc_thread_allocated twice, at its start and its end;
// the calling thread charges the phase it is in at each phase change
// (store_put_alloc_to), under the op-lock, through MemStore.put_alloc_*.
// gc_thread_allocated is the thread's own count only under vgc: under another
// collector the counters are not a census (store_put_docs_alloc_99_test.v
// says so and skips).
const put_alloc_prep = 0
const put_alloc_cold = 1
const put_alloc_stage = 2
const put_alloc_commit = 3
const put_alloc_merge = 4
const put_alloc_lineage = 5
const put_alloc_phases = 6
const put_alloc_names = ['prep', 'cold reads', 'staging', 'commit+parts', 'merges', 'lineage']

__global (
	store_put_alloc_bytes [6]u64
	store_put_alloc_calls u64
	// the workers that outlive a call (merge jobs, the lineage sweep) in
	// flight: raised at the spawn, dropped after the worker charged its bytes
	store_put_alloc_bg u64
	// cx-platform-store#99 slice 2: staging's bytes split by what allocated
	// them (put_stage_split_names), counted only while a reader turns the
	// split on — off, a staging part change is one branch
	store_put_stage_split    [6]u64
	store_put_stage_split_on bool
)

// the parts of staging the split reads: whatever the parts below do not
// name; the store's lists and hot maps grown to the batch
// (store_put_docs_reserve); the hot maps' and order lists' copies of each key
// (documents, row nodes, aliases); the acts (stream heads, advances); the
// answer and the undo list of documents; the alias reads (the previous target
// and its undo entry)
const put_stage_other = 0
const put_stage_reserve = 1
const put_stage_keys = 2
const put_stage_acts = 3
const put_stage_answer = 4
const put_stage_alias_read = 5
const put_stage_names = ['other', 'maps + lists re-reserve', 'key copies', 'acts', 'answer + undo',
	'alias read']

// store_put_alloc_bg_start / _done bracket a worker that can outlive its call
@[inline]
fn store_put_alloc_bg_start() {
	stdatomic.add_u64(&store_put_alloc_bg, 1)
}

@[inline]
fn store_put_alloc_bg_done() {
	stdatomic.sub_u64(&store_put_alloc_bg, 1)
}

// store_put_alloc_add charges n bytes to phase ph (any thread)
@[inline]
fn store_put_alloc_add(ph int, n u64) {
	// stdatomic.add_u64 takes an int delta
	mut r := n
	for r > u64(max_i32) {
		stdatomic.add_u64(&store_put_alloc_bytes[ph], max_i32)
		r -= u64(max_i32)
	}
	stdatomic.add_u64(&store_put_alloc_bytes[ph], int(r))
}

// store_put_alloc_snapshot — every phase's count now
fn store_put_alloc_snapshot() []u64 {
	mut out := []u64{len: put_alloc_phases}
	for i in 0 .. put_alloc_phases {
		out[i] = stdatomic.load_u64(&store_put_alloc_bytes[i])
	}
	return out
}

// store_put_alloc_begin starts the calling thread's meter for a put-docs call
// (under the op-lock); false when one is already running (a nested call), and
// the outer call's meter keeps charging
fn store_put_alloc_begin(mut ms MemStore) bool {
	if ms.put_alloc_on {
		return false
	}
	ms.put_alloc_ph = put_alloc_stage
	ms.put_alloc_sub = put_stage_other
	ms.put_alloc_tid = sync.thread_id()
	ms.put_alloc_mark = gc_thread_allocated()
	ms.put_alloc_on = true
	stdatomic.add_u64(&store_put_alloc_calls, 1)
	return true
}

// store_put_alloc_to charges the calling thread's bytes since the last change
// to the phase it was in and enters phase ph; it answers the phase it left
// (-1: no meter running, or another thread's — a background checkpoint's
// lineage drain — nothing charged)
fn store_put_alloc_to(mut ms MemStore, ph int) int {
	if !ms.put_alloc_on || ms.put_alloc_tid != sync.thread_id() {
		return -1
	}
	now := gc_thread_allocated()
	store_put_alloc_add(ms.put_alloc_ph, now - ms.put_alloc_mark)
	if store_put_stage_split_on && ms.put_alloc_ph == put_alloc_stage {
		store_put_stage_split[ms.put_alloc_sub] += now - ms.put_alloc_mark
	}
	old := ms.put_alloc_ph
	ms.put_alloc_ph = ph
	ms.put_alloc_mark = now
	return old
}

// store_put_alloc_back returns to the phase store_put_alloc_to left
fn store_put_alloc_back(mut ms MemStore, old int) {
	if old >= 0 {
		store_put_alloc_to(mut ms, old)
	}
}

// store_put_alloc_end charges the last stretch and stops the meter the call
// began
fn store_put_alloc_end(mut ms MemStore, began bool) {
	if !began {
		return
	}
	store_put_alloc_to(mut ms, put_alloc_stage)
	ms.put_alloc_on = false
	ms.put_alloc_sub = put_stage_other
}

// store_put_stage_sub — while the split is on and the calling thread's meter
// is in staging: charges staging's bytes since the last change to the part
// it was in and enters part `sub`; answers the part it left (-1: split off,
// no meter, or another thread's — nothing charged)
@[inline]
fn store_put_stage_sub(mut ms MemStore, sub int) int {
	if !store_put_stage_split_on {
		return -1
	}
	return store_put_stage_sub_on(mut ms, sub)
}

fn store_put_stage_sub_on(mut ms MemStore, sub int) int {
	if !ms.put_alloc_on || ms.put_alloc_ph != put_alloc_stage
		|| ms.put_alloc_tid != sync.thread_id() {
		return -1
	}
	now := gc_thread_allocated()
	store_put_alloc_add(put_alloc_stage, now - ms.put_alloc_mark)
	store_put_stage_split[ms.put_alloc_sub] += now - ms.put_alloc_mark
	ms.put_alloc_mark = now
	old := ms.put_alloc_sub
	ms.put_alloc_sub = sub
	return old
}

// store_put_stage_back returns to the part store_put_stage_sub left
@[inline]
fn store_put_stage_back(mut ms MemStore, old int) {
	if old >= 0 {
		store_put_stage_sub_on(mut ms, old)
	}
}

// store_put_stage_split_snapshot — every staging part's count now
fn store_put_stage_split_snapshot() []u64 {
	mut out := []u64{len: put_stage_names.len}
	for i in 0 .. put_stage_names.len {
		out[i] = store_put_stage_split[i]
	}
	return out
}

// ── the workers' ranges: each reads its own thread's count twice ───────────

fn store_put_docs_prep_range_w(ms &MemStore, h cx.Node, docs []cx.Node, lo int, hi int) []PutPrep {
	m0 := gc_thread_allocated()
	r := store_put_docs_prep_range(ms, h, docs, lo, hi)
	store_put_alloc_add(put_alloc_prep, gc_thread_allocated() - m0)
	return r
}

fn store_put_docs_cold_read_range_w(st &ColdStack, lin &LinStack, preps []PutPrep, names []string, lo int, hi int, out &ColdReads) {
	m0 := gc_thread_allocated()
	store_put_docs_cold_read_range(st, lin, preps, names, lo, hi, out)
	store_put_alloc_add(put_alloc_cold, gc_thread_allocated() - m0)
}

fn store_put_docs_graph_range_w(preps []PutPrep, lo int, hi int) []DocGraph {
	m0 := gc_thread_allocated()
	r := store_put_docs_graph_range(preps, lo, hi)
	store_put_alloc_add(put_alloc_stage, gc_thread_allocated() - m0)
	return r
}

fn store_lineage_drain_on_w(msp &MemStore, pend []string, acts []StoreAdvance) {
	m0 := gc_thread_allocated()
	store_lineage_drain_on(msp, pend, acts)
	store_put_alloc_add(put_alloc_lineage, gc_thread_allocated() - m0)
}
