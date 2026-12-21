@[has_globals]
module store

import os
import time
import sync.stdatomic

// store_lineage_merge_bg.v — cx-platform-store#26: a put-docs commit on a
// local columnar table merges its lineage segments on a worker, off the
// commit. The seal's segment work already ran beside the commit's part and
// refs work (store_lineage_seal_prep on a worker), but it was the longer of
// the two whenever a merge was due: the caller waited for it after its own
// work was done (LinSealPrep wait 252 of put-docs' 4,194 calling-thread
// samples, lin_merge_group_to 355 of the seal worker's 685, w26 2M on box-2,
// store 691c668).
//
// The shape is the refs levels' (store_columnar_merge_bg.v): the job reads
// the segments as the seal published them (shared, never closed by the
// worker), writes ONE new segment file and nothing else, and a later seal
// names it.
//   - a put-docs commit's seal that finds a group due (lin_seal_merge_group)
//     with no job in flight writes its own segment, leaves the group as it
//     is, and starts the job once its sidecar is in place
//   - a put-docs commit's seal that finds the job still running adds its
//     segment above the job's and merges nothing
//   - the first seal that finds it done names the merged segment in place of
//     the segments it joined (store_lineage_merge_take); any other seal, a gc
//     and a close wait for it first
//   - the job's file is named by no sidecar until that seal, so a crash
//     leaves the segments the last sidecar names; the seal's sweep skips it
//     while it is the job's (store_lineage_merge_owns)

// lin_merge_bg_min — a group of fewer acts than this merges on the seal: its
// merge costs less than a commit's own legs (col_merge_bg_min's reason)
const lin_merge_bg_min = 16384

// store_lineage_merge_jobs counts the lineage merges started on a worker
__global (
	store_lineage_merge_jobs u64
)

@[heap]
struct LinMergeJob {
	// the segments as published when the job started; the job merges
	// segs[at .. at + k]
	segs  []&LinCold
	names []string
	k     int
	at    int
	path  string // the merged segment's file
	tmp   string
	flush bool
mut:
	done u64
	sum  string
	fail bool
}

// store_lineage_merge_bg_due answers whether the top `k` segments are a group
// for the worker: CXLIN003 segments holding at least ms.lin_merge_min acts
fn store_lineage_merge_bg_due(ms &MemStore, segs []&LinCold, k int) bool {
	if k < 2 || k > segs.len {
		return false
	}
	mut n := 0
	for sg in segs[segs.len - k..] {
		if !sg.v3 || sg.raw != unsafe { nil } {
			return false
		}
		n += sg.nacts
	}
	return n >= ms.lin_merge_min
}

// store_lineage_merge_owns answers whether the directory entry `e` is the
// in-flight job's file (its temp or its segment), which a seal's sweep keeps
fn store_lineage_merge_owns(ms &MemStore, e string) bool {
	if ms.lin_merge == unsafe { nil } {
		return false
	}
	j := ms.lin_merge
	return e == os.base(j.path) || e == os.base(j.tmp)
}

fn store_lineage_merge_run(mut job LinMergeJob) {
	store_lineage_merge_work(mut job) or { job.fail = true }
	stdatomic.store_u64(&job.done, 1)
}

// store_lineage_merge_work — lin_merge_segment's work on the job's own copy
// of the segment list
fn store_lineage_merge_work(mut job LinMergeJob) ! {
	mut sp := cold_spill_open(job.tmp, cold_spill_chunk)!
	lin_merge_group_to(job.segs[job.at..job.at + job.k], mut sp) or {
		sp.abort()
		os.rm(job.tmp) or {}
		return err
	}
	sp.land_at(job.flush) or {
		os.rm(job.tmp) or {}
		return err
	}
	os.mv(job.tmp, job.path) or {
		os.rm(job.tmp) or {}
		return err
	}
	job.sum = sp.sum
}

fn store_lineage_merge_wait(ms &MemStore) {
	for stdatomic.load_u64(&ms.lin_merge.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
}

// store_lineage_merge_drop waits for an in-flight job and removes its file: a
// close, which leaves the segments without it
fn store_lineage_merge_drop(mut ms MemStore) {
	if ms.lin_merge == unsafe { nil } {
		return
	}
	store_lineage_merge_wait(ms)
	j := ms.lin_merge
	ms.lin_merge = unsafe { nil }
	os.rm(j.tmp) or {}
	os.rm(j.path) or {}
}

// store_lineage_merge_spawn starts a job for the group the policy names over
// the published segments, when there is one and no job is in flight. Caller
// holds the op lock (it draws the segment's generation).
fn store_lineage_merge_spawn(mut ms MemStore, flush bool) {
	if ms.lin_merge != unsafe { nil } || ms.lin_cold == unsafe { nil } || ms.lineage_path == '' {
		return
	}
	segs := ms.lin_cold.segs
	k := lin_seal_merge_group(segs.map(it.nacts), store_cold_cap(ms))
	if !store_lineage_merge_bg_due(ms, segs, k) {
		return
	}
	// cx-platform-store#99: the job's setup is the merges' bytes
	mph := store_put_alloc_to(mut ms, put_alloc_merge)
	defer {
		store_put_alloc_back(mut ms, mph)
	}
	ms.lin_gen++
	path := os.join_path(os.dir(ms.lineage_path), store_lin_prefix(ms) + '${ms.lin_gen:08}')
	mut job := &LinMergeJob{
		segs:  segs.clone()
		names: ms.lin_cold.names.clone()
		k:     k
		at:    segs.len - k
		path:  path
		tmp:   path + '.tmp.${os.getpid()}'
		flush: flush
	}
	ms.lin_merge = job
	store_lineage_merge_jobs++
	store_put_alloc_bg_start()
	spawn store_lineage_merge_run_w(mut job)
}

// LinMergeTaken — what store_lineage_merge_take did: `pending` when the job
// was left running, else the merged segment it spliced in (nil for none)
struct LinMergeTaken {
	pending bool
	merged  &LinCold = unsafe { nil }
	name    string
}

// store_lineage_merge_take adopts a finished job into the seal's copy of the
// segment list (segs/names/sums): the merged segment stands where the
// segments it joined stood. A job not done is left running when `wait` is
// false. A job that failed, whose segments the list no longer holds where it
// took them, or whose file was written with no flush for a seal that flushes,
// is dropped: the seal then merges as before.
fn store_lineage_merge_take(mut ms MemStore, mut segs []&LinCold, mut names []string, mut sums []string, flush bool, wait bool) LinMergeTaken {
	if ms.lin_merge == unsafe { nil } {
		return LinMergeTaken{}
	}
	if stdatomic.load_u64(&ms.lin_merge.done) == 0 || (ms.lin_merge_hold && !wait) {
		if !wait {
			return LinMergeTaken{
				pending: true
			}
		}
		store_lineage_merge_wait(ms)
	}
	j := ms.lin_merge
	ms.lin_merge = unsafe { nil }
	end := j.at + j.k
	if j.fail || (flush && !j.flush) || names.len < end || names[j.at..end] != j.names[j.at..end] {
		os.rm(j.tmp) or {}
		os.rm(j.path) or {}
		return LinMergeTaken{}
	}
	merged := lin_cold_open(j.path, j.sum) or {
		os.rm(j.path) or {}
		return LinMergeTaken{}
	}
	name := os.base(j.path)
	mut nl := segs[..j.at].clone()
	nl << merged
	nl << segs[end..]
	mut nn := names[..j.at].clone()
	nn << name
	nn << names[end..]
	mut ns := sums[..j.at].clone()
	ns << j.sum
	ns << sums[end..]
	// the seal's copies take the spliced lists (locals moved, not shared)
	segs = unsafe { nl }
	names = unsafe { nn }
	sums = unsafe { ns }
	return LinMergeTaken{
		merged: merged
		name:   name
	}
}

// store_lineage_merge_run_w — a lineage merge job on its worker; its bytes are
// the merges' (cx-platform-store#99)
fn store_lineage_merge_run_w(mut job LinMergeJob) {
	m0 := gc_thread_allocated()
	store_lineage_merge_run(mut job)
	store_put_alloc_add(put_alloc_merge, gc_thread_allocated() - m0)
	store_put_alloc_bg_done()
}
