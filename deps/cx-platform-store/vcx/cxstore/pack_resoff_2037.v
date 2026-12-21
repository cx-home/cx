module cxstore

import os
import sync.stdatomic

// cx-private#2037 P22X (CX_2037_RESOFF=1): the active log's block reservation
// (held_reserve: fcntl F_PREALLOCATE + fstat) made by the writer of a deferred
// append's bytes, after the store's op-lock is let go, not by the append that
// takes the bytes' place under it. W2 64 writers 30 s on the landing env (box-2
// READ 2, measure/p22xa4 fla230): 146 reservations under the lock, 0.107 s of
// the leader's 0.269 s f-log-append, 24 of them over 1 ms (0.085 s). The
// reservation is a hint (the file's size and the log's format are unchanged;
// an append into blocks the file does not own allocates them as it writes), so
// one that fails is counted and the write goes on.

struct ResOffG {
mut:
	on u64 // 0 = not read yet, 1 = off, 2 = on
	n  [3]u64
	// fail — tests: every reservation made off the lock fails (resoff_fail_set)
	fail u64
}

const resoff_g = unsafe { &ResOffG(counter_struct_noscan(sizeof(ResOffG))) }

// resoff_fail_set — tests: every reservation made off the lock fails (true) or not
pub fn resoff_fail_set(on bool) {
	unsafe { stdatomic.store_u64(&resoff_g.fail, if on { u64(1) } else { u64(0) }) }
}

pub fn resoff_on() bool {
	mut st := unsafe { stdatomic.load_u64(&resoff_g.on) }
	if st == 0 {
		st = if os.getenv('CX_2037_RESOFF') != '0' { u64(2) } else { u64(1) }
		unsafe { stdatomic.store_u64(&resoff_g.on, st) }
	}
	return st == 2
}

// resoff_set — tests: the switch on or off for this process (0 = read the env again)
pub fn resoff_set(on int) {
	v := if on > 0 {
		u64(2)
	} else if on == 0 {
		u64(0)
	} else {
		u64(1)
	}
	unsafe { stdatomic.store_u64(&resoff_g.on, v) }
}

// res_count — 0 a reservation made under the owner's op-lock (an append's
// place taken, or a deferred append written under the lock by its settle); 1
// one made by a deferred append's writer off the lock; 2 one of those failed
fn res_count(k int) {
	unsafe { stdatomic.add_u64(&resoff_g.n[k], 1) }
}

// res_counts — (under the lock, off the lock, failed off the lock)
pub fn res_counts() (u64, u64, u64) {
	return unsafe { stdatomic.load_u64(&resoff_g.n[0]) }, unsafe { stdatomic.load_u64(&resoff_g.n[1]) }, unsafe { stdatomic.load_u64(&resoff_g.n[2]) }
}

// held_reserve_owed — the reservation a deferred append owes (`n` bytes past
// the file's owned blocks), made by its writer before the write; `locked`
// when that writer is a settle under the op-lock. A failure is counted, never
// fatal: the write that follows allocates its blocks as it writes, and a
// volume out of space fails that write.
fn held_reserve_owed(fd int, n i64, locked bool) bool {
	res_count(if locked { 0 } else { 1 })
	if unsafe { stdatomic.load_u64(&resoff_g.fail) } == 1 || !held_reserve(fd, n) {
		res_count(2)
		return false
	}
	return true
}
