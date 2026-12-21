@[has_globals]
module store

import os
import sync.stdatomic

// store_cold_cevict.v — cx-private#2037 LEVERS (switch CX_2037_CEVICT): the
// cold block cache drops a level's blocks when the level's image is closed
// (merged away, or its stack dropped), so a store whose levels turn over does
// not fill the cache's bound with blocks no lookup can read again.

__global (
	g_cold_cevict       u64 // 0 = not read yet, 1 = on, 2 = off
	g_cold_cevict_drops u64 // blocks dropped at their image's close
)

// cold_cevict_on — CX_2037_CEVICT (default on; =0 the base: a closed image's
// blocks leave only by the clock), read once.
fn cold_cevict_on() bool {
	mut s := stdatomic.load_u64(&g_cold_cevict)
	if s == 0 {
		s = if os.getenv('CX_2037_CEVICT') == '0' { u64(2) } else { u64(1) }
		stdatomic.store_u64(&g_cold_cevict, s)
	}
	return s == 1
}

// cold_cevict_set sets the switch (tests); answers the old setting.
fn cold_cevict_set(on bool) bool {
	old := cold_cevict_on()
	stdatomic.store_u64(&g_cold_cevict, if on { u64(1) } else { u64(2) })
	return old
}

// cold_cevict_drops — the blocks dropped at their image's close.
fn cold_cevict_drops() u64 {
	return stdatomic.load_u64(&g_cold_cevict_drops)
}

// cold_cache_drop_image drops every cached block of image `id` (its close):
// each shard scanned once under its lock; the buffers freed. Answers the
// blocks dropped.
fn cold_cache_drop_image(id u64) int {
	mut n := 0
	for mut sh in g_cold_cache {
		sh.mu.lock()
		for i in 0 .. sh.ents.len {
			k := sh.ents[i].key
			if k == 0 || k >> 32 != id {
				continue
			}
			en := sh.ents[i].n
			sh.slots.delete(k)
			unsafe { C.free(sh.ents[i].buf) }
			sh.bytes -= i64(en)
			stdatomic.sub_u64(&g_cold_cache_bytes, en)
			sh.ents[i] = ColdCacheEnt{}
			sh.free << i
			n++
		}
		sh.mu.unlock()
	}
	if n > 0 {
		stdatomic.add_u64(&g_cold_cevict_drops, n)
	}
	return n
}
