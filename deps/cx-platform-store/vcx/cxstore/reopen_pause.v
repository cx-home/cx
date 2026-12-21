@[has_globals]
module cxstore

import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/225 S1: a test-only pause in reopen_packs,
// after the held set is read from b.packs and before the per-path stat/open loop indexes it — the
// window in which a store-close that held no op-lock emptied b.packs under a fold worker's commit
// (array.get: index out of range 8, 0). One-shot: the first reopen after the arm pauses; the
// counters say whether it is still paused. Production cost: one atomic load per reopen.

const g_reopen_pause_armed = stdatomic.new_atomic(u64(0))

__global (
	g_reopen_pause_ms      u64
	g_reopen_pause_paused  u64
	g_reopen_pause_resumed u64
)

// reopen_pause_arm — the next reopen_packs (on any thread) sleeps `ms` milliseconds once
pub fn reopen_pause_arm(ms int) {
	stdatomic.store_u64(&g_reopen_pause_ms, u64(ms))
	mut a := unsafe { g_reopen_pause_armed }
	a.store(1)
}

// reopen_pause_counts — (pauses begun, pauses ended)
pub fn reopen_pause_counts() (u64, u64) {
	return stdatomic.load_u64(&g_reopen_pause_paused), stdatomic.load_u64(&g_reopen_pause_resumed)
}

@[inline]
fn reopen_pause_point() {
	mut a := unsafe { g_reopen_pause_armed }
	if a.load() == 0 || !a.compare_and_swap(1, 0) {
		return
	}
	stdatomic.add_u64(&g_reopen_pause_paused, 1)
	time.sleep(i64(stdatomic.load_u64(&g_reopen_pause_ms)) * time.millisecond)
	stdatomic.add_u64(&g_reopen_pause_resumed, 1)
}
