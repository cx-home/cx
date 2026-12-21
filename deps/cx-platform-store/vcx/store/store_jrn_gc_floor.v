@[has_globals]
module store

import os
import sync

// https://github.com/cx-home/v/issues/125 slice S1b-S (DESIGN-125 (26)): a journal's run append is a
// bulk writer on one thread. Its collector paced at the adaptive ~2 MB headroom: 805 collections
// over 768,000 records, about 25 % of the row's time (pv125-p4j S0/S1, box-p cell p4j-t1). At a
// 6 MB floor the row reads 256 collections and its peak stays under bar 1's (18.14 MB at 768,000
// against 18.62). So a store's first appended page holds gc_set_headroom_floor_mb(6) until the
// store's last close, and moves the trigger now (gc_hold_trigger_mb) so the first stretch is paced
// at the floor too. Sessions count under a mutex (as store_bulk_gc.v's): the first puts the floor,
// the last gives back the floor the first found. An operator's VGC_NEXT_GC_MB or VGC_GC_PERCENT is
// left as set: no floor then.
// https://github.com/cx-home/v/issues/125 S1c-S (DESIGN-125 (27)): the floor holds only while the
// heap is at most the cap below (gc_set_headroom_floor_cap_mb): a flat 6 MB over a larger live set added
// 0.585 MB to store 212's appends (S1 read); under the cap the row's 768,000 keeps its pacing.
// The first page's trigger hold obeys the same cap (second cut, design-v125l 03:14 ET 12-19).
// https://github.com/cx-home/cx-platform-store/issues/197 B2-3 (DESIGN-197 rev 2): the cap is 7 MB, not 12 —
// the row's growth 12,000 -> 768,000 reads +2.69 MB against +3.72 at 12, bars 1 and 3 kept (box-p p4n-t6),
// and store 212's appends 0.218 MB (bar 0.30), its no-append arm +0.038 MB (bar 0.10).
const store_jrn_gc_floor_mb = 6

const store_jrn_gc_floor_cap_mb = 7

const store_jrn_gc_floor_mu = &sync.Mutex(sync.new_mutex())

__global (
	g_store_jrn_gc_floor_n        int // stores in a journal append session
	g_store_jrn_gc_floor_prev     int // the floor the first one found (MB; 0: none)
	g_store_jrn_gc_floor_cap_prev int // the floor's heap cap the first one found (MB; 0: none)
)

// store_jrn_gc_floor_hold starts `ms`'s journal append session (once; a no-op without a collector
// to pace or with the operator's pacing).
fn store_jrn_gc_floor_hold(mut ms MemStore) {
	$if vgc ? {
		if ms.jrn_gc_floor != 0 {
			return
		}
		if os.getenv('VGC_GC_PERCENT') != '' || os.getenv('VGC_NEXT_GC_MB') != '' {
			return
		}
		store_jrn_gc_floor_mu.lock()
		if ms.jrn_gc_floor == 0 {
			if g_store_jrn_gc_floor_n == 0 {
				g_store_jrn_gc_floor_prev = gc_set_headroom_floor_mb(store_jrn_gc_floor_mb)
				g_store_jrn_gc_floor_cap_prev =
					gc_set_headroom_floor_cap_mb(store_jrn_gc_floor_cap_mb)
				h := gc_hold_trigger_mb(store_jrn_gc_floor_mb)
				// S1c-S second cut: the hold obeys the cap as the floor does — over the cap it
				// is given back at once (store 212's appends: 1.20 MB with it kept, 0.22 without)
				if h.held != 0
					&& h.live + u64(store_jrn_gc_floor_mb) * 1048576 > u64(store_jrn_gc_floor_cap_mb) * 1048576 {
					gc_release_trigger(h)
				}
			}
			g_store_jrn_gc_floor_n++
			ms.jrn_gc_floor = store_jrn_gc_floor_mb
		}
		store_jrn_gc_floor_mu.unlock()
	}
}

// store_jrn_gc_floor_release ends `ms`'s journal append session, if it has one (its last close).
fn store_jrn_gc_floor_release(mut ms MemStore) {
	if ms.jrn_gc_floor == 0 {
		return
	}
	$if vgc ? {
		store_jrn_gc_floor_mu.lock()
		if ms.jrn_gc_floor != 0 {
			ms.jrn_gc_floor = 0
			g_store_jrn_gc_floor_n--
			if g_store_jrn_gc_floor_n == 0 {
				gc_set_headroom_floor_mb(g_store_jrn_gc_floor_prev)
				gc_set_headroom_floor_cap_mb(g_store_jrn_gc_floor_cap_prev)
			}
		}
		store_jrn_gc_floor_mu.unlock()
	}
}
