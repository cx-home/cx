module fabric

// cx-platform-fabric#11 (the peak under ten publishers: 55 - 65 MB against
// NATS core's 37 - 48, box-p r2): the collector scales its headroom by the
// threads that allocated since its last cycle — a grace for a program whose
// threads each build a working set. This daemon's allocating threads are its
// publishers' readers, and what one allocates is an event frame that is
// garbage once its subscribers hold it: ten publishers took the headroom from
// 8 MB to 113 - 172 MB for the next cycle (the daemon's collector trace, the
// last line of the 10-publisher row), so the heap could grow by the whole
// row before it was collected. The daemon asks at its start for a headroom
// that does not scale with its threads (fabric_serve_gc_pacing), unless the
// operator set VGC_HEADROOM_PER_THREAD in the environment.

fn test_the_daemon_asks_for_a_headroom_that_does_not_scale_with_its_threads() {
	got := fabric_serve_gc_pacing()
	$if vgc ? {
		assert got == false, 'the per-thread scaling is still on'
		assert vgc_headroom_per_thread == false
		// asked again, it stays
		assert fabric_serve_gc_pacing() == false
		// and a headroom that stops at fs_gc_headroom_cap (box-p r3: with the
		// scaling off alone the peak stayed, 52 against 53 MB — the headroom
		// still doubled to 16 MB under the publishers; held at 8 MB the peak
		// read 41 MB, the rates as before)
		assert vgc_headroom_cap == fs_gc_headroom_cap
	} $else {
		assert got == false
	}
	assert fs_gc_headroom_cap == u64(8 * 1024 * 1024)
}

// cx-platform-fabric#5 peak memory (one process a node, fabric.md §10.1): a
// fabric-serve that hosts its store daemon paces that one heap for the store's
// shape too — 27-45 threads, 3-7 of them allocating a cycle over a live set of
// 4-5 MB. The collector's stash batch scaled by the live threads stranded
// 11-12 MB of free spans (fabric-mem-a 19:17 ET 11-29) and its adaptive
// headroom paced 4 MB live to 13-16 MB; the daemon keeps the one-thread
// batch and pins the headroom at fs_hosted_headroom, unless the operator set
// VGC_POOL_BATCH_THREADS / VGC_NEXT_GC_MB / VGC_HEADROOM_MB. box-d3 x86, 3x1
// one process a node (fab5l/steps3.status): 39-40 MB a node as it was, 31 with
// the one-thread batch, 27 with the headroom pinned at 2 MB too, the rate the same.
fn test_a_daemon_hosting_its_store_keeps_the_one_thread_batch_and_a_pinned_headroom() {
	batch, pinned := fabric_serve_hosted_gc_pacing()
	$if vgc ? {
		assert batch == false, 'the stash batch still scales with the threads'
		assert vgc_tpool_batch_threads == 0
		assert pinned == fs_hosted_headroom
		assert vgc_headroom_pinned
		assert vgc_headroom == fs_hosted_headroom
		assert vgc_headroom_min == fs_hosted_headroom
	} $else {
		assert batch == false
		assert pinned == 0
	}
	assert fs_hosted_headroom == u64(2 * 1024 * 1024)
}

// cx-platform-fabric#5 peak memory, the GOGC term (fabric-mem-b 23:1x ET 11-29,
// issuecomment-7268526946): with the headroom pinned at 2 MB the hosted heap is
// still paced to twice its marked set — the goal is the marked set plus the larger
// of the headroom and marked x GOGC / 100, and several allocating threads keep
// Go's 100 (gctrace on g1's leader at 3x1: marked=6MB goal=12-13MB
// headroom=2048KB); 32-33 MB a node against the bar's 29.4. The daemon lowers the
// term to fs_hosted_gc_percent (gc_set_percent), unless the operator set
// VGC_GC_PERCENT: 50 — box-p arm64, 3x1 one process a node (box-p-fmembb1, kit
// cx-fmemb-R-d0a97ec, VGC_GC_PERCENT): 100 read 32 MB a node at 1,856/s, 50
// read 27 at 1,838/s and 25 read 27 at 656/s (p99 14.8 ms against 8.3); 25 buys
// no memory over 50 and costs the rate. A goal near 1.25-1.5x the marked set (soft-limit proxy, box-2
// arm64, x2) read 28-30 MB a node, the rate the same.
fn test_a_daemon_hosting_its_store_lowers_its_gogc_term() {
	got := fabric_serve_hosted_gc_percent()
	$if vgc ? {
		assert got == fs_hosted_gc_percent
		assert gc_gc_percent() == fs_hosted_gc_percent
	} $else {
		assert got == 0
	}
	assert fs_hosted_gc_percent == 50
}
