@[has_globals]
module cxstore

import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/225 S2: a test-only hold at the entry of a
// background fold worker's commit — its merge is written, it has not yet taken the op-lock (the
// refs layer calls fold_commit_pause_point() there, so a locked close is never held behind it).
// A test arms it, the first worker to reach the point holds there until the test releases it,
// and the store can take its final close meanwhile. One-shot, the shape of reopen_pause.v (S1).
// Production cost: one atomic load per fold commit.

const g_fold_commit_pause_armed = stdatomic.new_atomic(u64(0))

__global (
	g_fold_commit_pause_hold    u64
	g_fold_commit_pause_paused  u64
	g_fold_commit_pause_resumed u64
)

// fold_commit_pause_arm — the next fold commit (on any thread) holds until fold_commit_pause_release
pub fn fold_commit_pause_arm() {
	stdatomic.store_u64(&g_fold_commit_pause_hold, 1)
	mut a := unsafe { g_fold_commit_pause_armed }
	a.store(1)
}

// fold_commit_pause_release — a held commit goes on; an armed point not yet reached is disarmed
pub fn fold_commit_pause_release() {
	mut a := unsafe { g_fold_commit_pause_armed }
	a.store(0)
	stdatomic.store_u64(&g_fold_commit_pause_hold, 0)
}

// fold_commit_pause_counts — (holds begun, holds ended)
pub fn fold_commit_pause_counts() (u64, u64) {
	return stdatomic.load_u64(&g_fold_commit_pause_paused), stdatomic.load_u64(&g_fold_commit_pause_resumed)
}

// fold_commit_pause_point — called by the fold worker after its merge, before the op-lock
@[inline]
pub fn fold_commit_pause_point() {
	mut a := unsafe { g_fold_commit_pause_armed }
	if a.load() == 0 || !a.compare_and_swap(1, 0) {
		return
	}
	stdatomic.add_u64(&g_fold_commit_pause_paused, 1)
	for stdatomic.load_u64(&g_fold_commit_pause_hold) != 0 {
		time.sleep(time.millisecond)
	}
	stdatomic.add_u64(&g_fold_commit_pause_resumed, 1)
}
