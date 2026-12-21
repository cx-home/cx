@[has_globals]
module store

import os
import sync.stdatomic

// store_w1lean_2037.v — cx-private#2037 LEVERS P13X (switch CX_2037_W1LEAN): the W1
// single-writer footprint. W1 1 writer (3,200 appends of 1 KB at durability full on
// a fresh journal) read a peak footprint of 20-22 MB against RocksDB's 9.8. The read
// (pp2037-p13xa, box-2 STREAMS/state/measure/p13xa/r1 + r2) found no switch that
// preallocates — base, arm and the arm with each of KIDX PACKFD C1 WAKE JCAP CEVICT
// SFOPEN off spread 19.5-25.7 MB — and a phys_footprint of 8-9 MB at 5 s and 12 s.
// The collector's marked set is a sawtooth: it climbs from ~1 MB to 5-6 MB and falls
// back at each refs checkpoint. What climbs is the hot refs tier, the records since
// the last checkpoint (census at the first freeze, 4,098 records = 1,026 appends:
// advances 505 KB, obj_roots 215 KB, doc_order 150 KB, doc_manifested 152 KB, aliases
// 107 KB, alias_manifested 107 KB, adv_pos 48 KB of keys and texts, before the maps'
// own slots): the floor of cxpack_checkpoint_floor (4,096) records lets it hold
// ~1,000 appends of state, and the collector's goal doubles it.
//
// On, a store checkpoints its hot refs every cxpack_checkpoint_floor_lean records
// (a quarter of the floor) until its own rule (one part in 128 of its live refs) is
// larger: the hot tier, and the live set it carries, stays a quarter of today's on a
// small store, and a large store's floor is unchanged. Off (the default), the floor is
// today's.

const cxpack_checkpoint_floor_lean = cxpack_checkpoint_floor / 4

__global g_w1lean u64 // 0 = not read yet, 1 = on, 2 = off

// w1lean_on — CX_2037_W1LEAN (default on, the landing default; =0 off), read once.
fn w1lean_on() bool {
	mut s := stdatomic.load_u64(&g_w1lean)
	if s == 0 {
		s = if os.getenv('CX_2037_W1LEAN') != '0' { u64(1) } else { u64(2) }
		stdatomic.store_u64(&g_w1lean, s)
	}
	return s == 1
}

// w1lean_set sets the switch (tests); answers the old setting.
fn w1lean_set(on bool) bool {
	old := w1lean_on()
	stdatomic.store_u64(&g_w1lean, if on { u64(1) } else { u64(2) })
	return old
}

// cxpack_floor_for_lean — the checkpoint floor of a store with `live` refs while the
// switch is on: one part in cxpack_checkpoint_live_share of them (cxpack_floor_for's
// rule), never under cxpack_checkpoint_floor_lean and never over
// cxpack_checkpoint_floor_max
fn cxpack_floor_for_lean(live int) int {
	share := live / cxpack_checkpoint_live_share
	if share <= cxpack_checkpoint_floor_lean {
		return cxpack_checkpoint_floor_lean
	}
	return if share > cxpack_checkpoint_floor_max { cxpack_checkpoint_floor_max } else { share }
}
