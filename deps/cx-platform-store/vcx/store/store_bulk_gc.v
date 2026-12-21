@[has_globals]
module store

import os
import sync

// cx-platform-store#26: a local columnar table's put-docs calls are a bulk
// load. Its collector ran at the process's GOGC term (100): at 10,000,000
// rows the cycles were 13-14 % of a call's calling thread (box-p-swq1p). The
// table's first put-docs call paces the collector for the store's bulk
// session, and the store's last close puts back the pacing the first session
// found (sessions count under a mutex). The pacing is held between calls: the
// collector paces its next cycle when one ends, so pacing set only inside
// each call left a cycle that ended between calls pacing the next call at 100
// (box-p-swr1).
//
// cx-platform-store#99, slice F1 (design re-plan 4, section 4): the session's
// pacing is a FLAT BUDGET of store_bulk_gc_budget_mb, not the 400 % growth term
// it was. While the budget is set the next collection starts when the heap has
// grown B megabytes over the smaller of the last two live sets, with at most
// one early collection in a row (the collector's grow gate may still add one
// before the heap takes a new arena): one collection per B megabytes allocated
// with a flat live set, at most two per B under real growth. Under the 400 %
// term a process that kept less alive collected more often (native / walker
// 1.35x the collections on kit 6), and a one-collection spike of +60 MB live
// raised the goal by 240 MB (10M memory 1.263). The growth term is left as it
// was. An operator's VGC_GC_PERCENT or VGC_NEXT_GC_MB is left as set: no
// budget then.
const store_bulk_gc_budget_mb = 144

const store_bulk_gc_mu = &sync.Mutex(sync.new_mutex())

__global (
	g_store_bulk_gc_n    int // stores in a bulk session
	g_store_bulk_gc_prev int // the budget the first one found (0: none)
)

// store_bulk_gc_hold starts `ms`'s bulk session (once; a no-op without a
// collector to pace or with the operator's pacing).
fn store_bulk_gc_hold(mut ms MemStore) {
	$if vgc ? {
		if ms.bulk_gc_term != 0 || os.getenv('VGC_GC_PERCENT') != ''
			|| os.getenv('VGC_NEXT_GC_MB') != '' {
			return
		}
		store_bulk_gc_mu.lock()
		if ms.bulk_gc_term == 0 {
			if g_store_bulk_gc_n == 0 {
				g_store_bulk_gc_prev = gc_set_flat_budget_mb(store_bulk_gc_budget_mb)
			}
			g_store_bulk_gc_n++
			ms.bulk_gc_term = store_bulk_gc_budget_mb
		}
		store_bulk_gc_mu.unlock()
	}
}

// store_bulk_gc_release ends `ms`'s bulk session, if it has one (its last close).
fn store_bulk_gc_release(mut ms MemStore) {
	if ms.bulk_gc_term == 0 {
		return
	}
	$if vgc ? {
		store_bulk_gc_mu.lock()
		if ms.bulk_gc_term != 0 {
			ms.bulk_gc_term = 0
			ms.lin_drain_buf = []u8{}
			ms.lin_enc = LinEncScratch{}
			g_store_bulk_gc_n--
			if g_store_bulk_gc_n == 0 {
				gc_set_flat_budget_mb(g_store_bulk_gc_prev)
			}
		}
		store_bulk_gc_mu.unlock()
	}
}
