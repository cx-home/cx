module store

import os

// cx-platform-store#26: the columnar arm of store_columnar_merge_bg.v (it names
// the table's files, store_col_root).

// store_columnar_merge_spawn starts a job for the group the policy names over
// the adopted stack, when there is one and no job is in flight. A group that
// holds a level written before CXREFS05 stays with the commit's own pair
// merge (store_columnar_stack_push).
fn store_columnar_merge_spawn(mut ms MemStore, flush bool) {
	if ms.col == unsafe { nil } || ms.col.merge != unsafe { nil } || ms.cold == unsafe { nil } {
		return
	}
	lv := ms.cold.levels
	k := store_columnar_merge_group(lv.map(it.size()), store_cold_cap(ms))
	if !store_columnar_merge_bg_due(ms, lv, k) {
		return
	}
	// cx-platform-store#99: the job's setup is the merges' bytes
	mph := store_put_alloc_to(mut ms, put_alloc_merge)
	defer {
		store_put_alloc_back(mut ms, mph)
	}
	mut zm := gc_thread_allocated()
	mut c := ms.col
	name := '${os.base(store_col_root(ms))}.level-${c.next}'
	c.next++
	path := os.join_path(os.dir(store_col_root(ms)), name)
	if c.merge_scr == unsafe { nil } {
		c.merge_scr = &ColdMergeScratch{}
	}
	mut job := &ColMergeJob{
		levels: lv.clone()
		names:  ms.cold.names.clone()
		sums:   ms.cold.sums.clone()
		k:      k
		at:     lv.len - k
		path:   path
		tmp:    path + '.tmp.${os.getpid()}'
		flush:  flush
		url:    ms.url
		scr:    c.merge_scr
	}
	c.merge = job
	zm = cold_merge_lap(cma_setup, zm)
	store_put_alloc_bg_start()
	spawn store_columnar_merge_run_w(mut job)
}

// store_columnar_merge_run_w — a merge job on its worker; its bytes are the
// merges' (cx-platform-store#99)
fn store_columnar_merge_run_w(mut job ColMergeJob) {
	m0 := gc_thread_allocated()
	store_columnar_merge_run(mut job)
	store_put_alloc_add(put_alloc_merge, gc_thread_allocated() - m0)
	store_put_alloc_bg_done()
}
