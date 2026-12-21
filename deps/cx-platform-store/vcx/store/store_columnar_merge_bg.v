module store

import os
import time
import sync.stdatomic

// store_columnar_merge_bg.v — cx-platform-store#26: a put-docs commit on a
// local columnar table merges its refs levels on a worker, off the commit.
// The level merge was the commit's longest leg (store_columnar_level_merge
// 1,250 of put-docs' 6,391 main-thread samples, w26 2M on box-2, store
// 8d7c298), and the caller waited for it on every commit that found a merge
// due.
//
// The shape is the cxpack background checkpoint's (store_cxpack_ckpt_bg.v,
// cx-private#784 S2b): the job reads the stack as the commit adopted it
// (shared, never closed by the worker), writes ONE new level file and nothing
// else, and the store adopts it at a later commit.
//   - a put-docs commit (ms.batch_frame) that lands its manifest with no job
//     in flight starts one when the merge policy (store_columnar_merge_group)
//     names a group of the adopted stack's top levels; it does not merge them
//     itself (store_columnar_stack_push, bg)
//   - a put-docs commit that finds the job still running pushes its level
//     above the job's levels and starts no other job
//   - the first commit that finds it done names the merged level in place of
//     the levels it joined (store_columnar_merge_take); any other commit, a
//     gc and a close wait for it first
//   - the job's file is named by no manifest until that commit, so a crash
//     leaves the stack the last manifest names; the adopt's sweep skips it
//     while it is the job's (store_columnar_merge_owns)

// col_merge_bg_min — a group of fewer records than this merges on the commit:
// its merge costs less than a commit's own legs, and a job per small group
// leaves a run of small commits stacking levels above a job still in flight
// (forty 25-doc commits: 8 levels where the policy keeps 6, and the job's
// buffers in the live heap)
const col_merge_bg_min = 16384

// store_columnar_merge_bg_due answers whether the top `k` levels are a group
// for the worker: CXREFS05 levels holding at least ms.col.merge_bg_min records
fn store_columnar_merge_bg_due(ms &MemStore, levels []&ColdRefs, k int) bool {
	if k < cold_group_fanin || k > levels.len {
		return false
	}
	mut n := 0
	for l in levels[levels.len - k..] {
		if !l.v5 {
			return false
		}
		n += l.size()
	}
	return n >= ms.col.merge_bg_min
}

@[heap]
struct ColMergeJob {
	// the stack as adopted when the job started; the job merges its top k
	// (levels[at .. at + k])
	levels []&ColdRefs
	names  []string
	sums   []string
	k      int
	at     int
	path   string // the merged level's file
	tmp    string
	flush  bool
	url    string
	// cx-platform-store#99 P3c: the table's merge scratch, this job's while
	// it runs (no other merge starts with a job in flight)
	scr &ColdMergeScratch = unsafe { nil }
mut:
	done u64
	sum  string
	fail string
}

// store_columnar_merge_owns answers whether the directory entry `e` is the
// in-flight job's file (its temp or its level), which the adopt's sweep keeps
fn store_columnar_merge_owns(ms &MemStore, e string) bool {
	if ms.col == unsafe { nil } || ms.col.merge == unsafe { nil } {
		return false
	}
	j := ms.col.merge
	return e == os.base(j.path) || e == os.base(j.tmp)
}

fn store_columnar_merge_run(mut job ColMergeJob) {
	store_columnar_merge_work(mut job) or { job.fail = err.msg() }
	stdatomic.store_u64(&job.done, 1)
}

// store_columnar_merge_work — store_columnar_level_merge's group arm, on the
// job's own snapshot of the stack
fn store_columnar_merge_work(mut job ColMergeJob) ! {
	mut zm := gc_thread_allocated()
	mut sp := cold_spill_open(job.tmp, cold_merge_spill_chunk) or {
		return error('columnar ${job.url}: level write failed: ${err.msg()}')
	}
	st := cold_stack_of(job.levels, job.names, job.sums)
	zm = cold_merge_lap(cma_open, zm)
	mut scr := if job.scr != unsafe { nil } { job.scr } else { &ColdMergeScratch{} }
	cold_merge_group_to_s(st, job.at, mut sp, mut scr) or {
		sp.abort()
		os.rm(job.tmp) or {}
		return error('columnar ${job.url}: level merge failed: ${err.msg()}')
	}
	zm = gc_thread_allocated()
	sp.land_at(job.flush) or {
		os.rm(job.tmp) or {}
		return error('columnar ${job.url}: level write failed: ${err.msg()}')
	}
	os.mv(job.tmp, job.path) or {
		os.rm(job.tmp) or {}
		return error('columnar ${job.url}: level rename failed: ${err.msg()}')
	}
	job.sum = sp.sum
	zm = cold_merge_lap(cma_land, zm)
}

fn store_columnar_merge_wait(ms &MemStore) {
	for stdatomic.load_u64(&ms.col.merge.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
}

// store_columnar_merge_drop waits for an in-flight job and removes its file:
// a gc or a close, which rewrites or leaves the stack without it
fn store_columnar_merge_drop(mut ms MemStore) {
	if ms.col == unsafe { nil } || ms.col.merge == unsafe { nil } {
		return
	}
	store_columnar_merge_wait(ms)
	mut c := ms.col
	j := c.merge
	c.merge = unsafe { nil }
	os.rm(j.tmp) or {}
	os.rm(j.path) or {}
}

// store_columnar_merge_take adopts a finished job into the commit's copy of
// the stack (levels/names/sums): the merged level stands where the levels it
// joined stood, and joins `fresh` (a failed commit removes it; the levels it
// joined stay the current stack's). A job not done is left running when
// `wait` is false. A job that failed, or whose levels the stack no longer
// holds where it took them, is dropped.
fn store_columnar_merge_take(mut ms MemStore, mut levels []&ColdRefs, mut names []string, mut sums []string, mut fresh []string, wait bool) {
	// cx-platform-store#99 P3c: the take's bytes (store_refs_merge_alloc.v)
	mut zm := gc_thread_allocated()
	defer {
		zm = cold_merge_lap(cma_take, zm)
	}
	if ms.col == unsafe { nil } || ms.col.merge == unsafe { nil } {
		return
	}
	if stdatomic.load_u64(&ms.col.merge.done) == 0 || ms.col.merge_hold {
		if !wait {
			return
		}
		store_columnar_merge_wait(ms)
	}
	mut c := ms.col
	j := c.merge
	c.merge = unsafe { nil }
	end := j.at + j.k
	if j.fail != '' || names.len < end || names[j.at..end] != j.names[j.at..end] {
		os.rm(j.tmp) or {}
		os.rm(j.path) or {}
		return
	}
	merged := cold_refs_open(j.path, j.sum) or {
		os.rm(j.path) or {}
		return
	}
	fresh << j.path
	mut nl := levels[..j.at].clone()
	nl << merged
	nl << levels[end..]
	mut nn := names[..j.at].clone()
	nn << os.base(j.path)
	nn << names[end..]
	mut ns := sums[..j.at].clone()
	ns << j.sum
	ns << sums[end..]
	// the commit's copies take the spliced lists (locals moved, not shared)
	levels = unsafe { nl }
	names = unsafe { nn }
	sums = unsafe { ns }
}
