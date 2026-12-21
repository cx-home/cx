module code

// native_par_frame_test.v — a native [par] loop's worker makes no block on the
// collector's heap for its own bookkeeping (https://github.com/cx-home/cx-private/issues/2052,
// fannkuch-redux's peak). native_par_part made its arena with two fresh empty
// lists (NArena.chunks, NArena.spare; a run's own arena takes the shared
// empty ones), each a block on the collector's heap made by the worker's
// thread, and the thread's wrapper made a third for the worker's answer —
// and a thread's first blocks there are pages of its own (fannkuch-redux 12
// on box-2, vmmap of the live run against the same program stopped before its
// workers start: the collector's heap region 640 KB -> 800 KB written over
// twelve workers). Here a worker function that does nothing runs through
// native_par_part 4,096 times on this thread: the collector's bytes since
// its last cycle do not move.

fn npf_nothing(c voidptr, env voidptr, lo i64, hi i64) int {
	return 0
}

fn test_a_par_worker_makes_no_collector_block() {
	ctx := &NativeCtx{}
	// once before the read, so nothing a first call sets up is counted
	assert native_par_part(voidptr(ctx), voidptr(npf_nothing), unsafe { nil }, 0, 1, unsafe { &NArena(nil) }) == 0
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for i in 0 .. 4096 {
		rc := native_par_part(voidptr(ctx), voidptr(npf_nothing), unsafe { nil }, i64(i), i64(i) + 1,
			unsafe { &NArena(nil) })
		assert rc == 0
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, '4,096 workers allocated enough to run ${gc_cycles() - c0} collection(s)'
	assert after - before < 4096, '4,096 workers made ${after - before} bytes of blocks on the collector\'s heap'
}
