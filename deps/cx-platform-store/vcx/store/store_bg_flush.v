module store

import cxstore
import os
import sync.stdatomic
import time

// DUR-1 (store.md §10.1, the `background` level): a store at `background`
// acknowledges a commit once its log append is written (page cache), as at
// `none`, and this flusher makes ONE `full` device flush of the store's logs
// whenever they hold bytes past its last flush (of each log that does, and of
// no other: cx-platform-store#60) or a background job of the store waits for
// one (store_job_defer_ms), at most every
// flush_interval_ms (default 100 — MongoDB's journal commitIntervalMs, the
// acknowledgement its default write concern gives). The flush runs off the
// op-lock: the lock is held only to read what to cover and to duplicate the
// descriptors (the #784 S0 path's take_sync_fd shape), so writers queue for
// no device flush. A `full` commit in the store still makes its own flush
// before its answer (the strongest-of-batch rule); the stop at close makes a
// last flush, so a clean close loses nothing.
@[heap]
struct StoreBgFlusher {
mut:
	stop    u64 // atomic: 1 asks the loop to end
	th      thread
	running bool
	// what the last flush covered (each log's flush_sig, store_bg_sigs' order)
	// and how many flushes it made — tests read them
	flushed_sigs []string
	flushes      u64
}

// store_bg_sigs — what a flush now would cover, a log at a time: every log
// the store appends commits to (the pack's active log, the manifest, the
// record and lineage logs), in store_bg_dup's order.
fn store_bg_sigs(ms &MemStore) []string {
	return [
		if ms.obj_pack != unsafe { nil } { ms.obj_pack.log_flush_sig() } else { '' },
		ms.manifest_log.flush_sig(),
		ms.rec_log.flush_sig(),
		ms.lineage_log.flush_sig(),
	]
}

// store_bg_dup — a duplicate of log i's descriptor (store_bg_sigs' order);
// -1 when the log holds none.
fn store_bg_dup(ms &MemStore, i int) int {
	return match i {
		0 { if ms.obj_pack != unsafe { nil } { ms.obj_pack.log_dup() } else { -1 } }
		1 { ms.manifest_log.dup_now() }
		2 { ms.rec_log.dup_now() }
		else { ms.lineage_log.dup_now() }
	}
}

// store_job_defer_ms — how long a background job of this store (a seal, a
// checkpoint, a fold) waits for the flusher's next device flush to cover its
// own `full` flushes (cxstore.sync_defer_begin; cx-platform-store#60): two
// intervals and a pass, at most half a second, at `background` while the
// flusher runs; 0 (the job flushes for itself) on any other store. The
// caller holds the op-lock.
fn store_job_defer_ms(ms &MemStore) int {
	if ms.durability != .background || ms.bg_flush == unsafe { nil } || ms.read_only {
		return 0
	}
	w := 2 * ms.flush_interval_ms + 20
	return if w > 500 { 500 } else { w }
}

// store_ckpt_defer_ms — how long a checkpoint job's `full` flush waits for a
// device flush begun after its last write to cover it (cxstore.sync_defer_begin):
// at `background` the flusher's (store_job_defer_ms); when the group-commit
// leader's last batch flushed `full` (ms.lead_full), its next log flush
// (cx-private#2037 P33X) — not by the store's default level: a `full` store
// whose commits ask `none` makes no flush to wait for, and its job would stay
// in flight for the whole wait (a first touch then takes the lock once more). Only a group-commit leader
// starts a checkpoint job, and at `full` it makes an F_FULLFSYNC of the log for
// every batch, ~5 ms apart on macOS: the job's own F_FULLFSYNC of its last file
// made each writer flush beside it wait for it at the device (+2.1-2.3 ms on 23
// to 25 flushes of a 3,200-append run, ~16 us an append) while a flush of the
// same drive's cache followed it anyway. The job now syncs that file plain and
// waits for that flush; nothing names the job's files before it returns, so
// durability is the same: a store idle past g_ckpt_cover_ms (200), or a join under
// the op-lock (sync_hurry_enter), gets the job's own flush as before.
// CX_2037_CKCOVER=0: the job flushes for itself (A/B rows).
fn store_ckpt_defer_ms(ms &MemStore) int {
	w := store_job_defer_ms(ms)
	if w > 0 || !ms.lead_full || ms.read_only {
		return w
	}
	if os.getenv('CX_2037_CKCOVER') == '0' {
		return 0
	}
	return g_ckpt_cover_ms
}

// store_bg_owed — the descriptors a flush owes (caller holds the op-lock):
// one for each log whose signature is not the one the last flush covered
// (cx-platform-store#60). A log with no bytes past its last flush gets no
// device flush: a `full` flush is a stall for every writer whose append
// meets it, and a store's commits append to the active log alone.
fn store_bg_owed(ms &MemStore, sigs []string, covered []string) []int {
	mut fds := []int{}
	for i, s in sigs {
		if i < covered.len && covered[i] == s {
			continue
		}
		fd := store_bg_dup(ms, i)
		if fd >= 0 {
			fds << fd
		}
	}
	return fds
}

fn store_bg_flush_start(mut ms MemStore) {
	if ms.bg_flush != unsafe { nil } || ms.read_only {
		return
	}
	mut f := &StoreBgFlusher{}
	f.running = true
	ms.bg_flush = f
	f.th = spawn store_bg_flush_loop(mut ms, mut f)
}

// store_bg_flush_stop ends the loop and makes the last flush (the caller may
// hold the op-lock: the loop never blocks on it, so the join cannot wait on
// the caller).
fn store_bg_flush_stop(mut ms MemStore) {
	if ms.bg_flush == unsafe { nil } {
		return
	}
	mut f := ms.bg_flush
	stdatomic.store_u64(&f.stop, 1)
	if f.running {
		f.th.wait()
		f.running = false
	}
	store_lock_enter(mut ms)
	// cx-platform-store#213 B: the steps the last commits left to the flusher's pass are not made
	// here: at the close its joins take the jobs (a seal started now would be the close's to
	// join, one more segment), and a store leaving `background` makes them at its next commit's
	// flush; a failed settle's mark goes with them (a flusher started again takes B again)
	ms.bg1_owed = false
	ms.bg1_err = ''
	sigs := store_bg_sigs(ms)
	if sigs != f.flushed_sigs {
		if ms.obj_pack != unsafe { nil } {
			ms.obj_pack.log_map_settle()
		}
		for fd in store_bg_owed(ms, sigs, f.flushed_sigs) {
			cxstore.active_log_fsync(fd, .full)
		}
		f.flushed_sigs = sigs
		f.flushes++
	}
	ms.bg_flush = unsafe { nil }
	store_lock_exit(mut ms)
}

fn store_bg_flush_loop(mut ms MemStore, mut f StoreBgFlusher) {
	for {
		// cx-platform-store#222 (design-store222f): the interval is read on the monotonic clock. Summed
		// as nominal 5 ms sleeps, a loaded box's timer slack (a 5 ms nanosleep of 50 ms and more on
		// box-2 at load 12-35) stretched a 1 s interval past 2.3 s — the records the commits wrote went
		// that much longer uncovered, and bg1_213's _222 case saw no pass (left=0, red alone on main)
		due := time.sys_mono_now() + u64(ms.flush_interval_ms) * 1_000_000
		for stdatomic.load_u64(&f.stop) == 0 {
			now := time.sys_mono_now()
			if now >= due {
				break
			}
			rest := int((due - now) / 1_000_000)
			step := if rest < 1 { 1 } else if rest < 5 { rest } else { 5 }
			time.sleep(step * time.millisecond)
		}
		if stdatomic.load_u64(&f.stop) != 0 {
			return
		}
		store_bg_flush_once(mut ms, mut f)
	}
}

// store_bg_flush_once — one pass: under the op-lock (taken without blocking,
// so a closer holding it can join this thread) read what is owed and
// duplicate the descriptors; off it, one `full` flush each.
fn store_bg_flush_once(mut ms MemStore, mut f StoreBgFlusher) {
	for !store_try_enter(mut ms) {
		if stdatomic.load_u64(&f.stop) != 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	h0 := if g_wl_stat { time.sys_mono_now() } else { u64(0) }
	// cx-platform-store#213 B: the steps the commits since the last pass left to it
	// (store_bg1_commit), made before this pass reads what its flush covers
	if ms.bg1_owed {
		store_bg_settle(mut ms) or {}
		if g_wl_stat {
			stdatomic.add_u64(&g_p2b_settles, 1)
		}
	}
	sigs := store_bg_sigs(ms)
	// a background job waiting for a device flush gets this pass's (one
	// device flush an interval, cx-platform-store#60): with no log to flush,
	// the active log's descriptor carries it
	waiting := cxstore.sync_deferred_waiting() != 0
	if sigs == f.flushed_sigs && !waiting {
		if g_wl_stat {
			p2b_tail(mut g_p2b_hold, &g_p2b_hold_max, time.sys_mono_now() - h0)
		}
		store_bg_exit(mut ms)
		return
	}
	mut fds := store_bg_owed(ms, sigs, f.flushed_sigs)
	if fds.len == 0 {
		for i in 0 .. sigs.len {
			fd := store_bg_dup(ms, i)
			if fd >= 0 {
				fds << fd
				break
			}
		}
	}
	// https://github.com/cx-home/cx-platform-store/issues/213: the space the next commits write into is
	// written here, off the op-lock and before this pass's flush: a commit's write into space
	// never written before waits for the device flush beside it
	mut z := &cxstore.ZeroAhead(unsafe { nil })
	if ms.obj_pack != unsafe { nil } {
		z = ms.obj_pack.zero_ahead_take()
	}
	// piece A: the mapped appends this flush covers, handed to the file system before it
	mut due := cxstore.MapDue{}
	if ms.obj_pack != unsafe { nil } {
		due = ms.obj_pack.log_map_due()
	}
	if g_wl_stat {
		p2b_tail(mut g_p2b_hold, &g_p2b_hold_max, time.sys_mono_now() - h0)
	}
	store_bg_exit(mut ms)
	if z != unsafe { nil } {
		z.run()
	}
	handed := due.run()
	for fd in fds {
		cxstore.active_log_fsync(fd, .full)
	}
	for !store_try_enter(mut ms) {
		if stdatomic.load_u64(&f.stop) != 0 {
			return
		}
		time.sleep(200 * time.microsecond)
	}
	if handed {
		if ms.obj_pack != unsafe { nil } {
			ms.obj_pack.log_map_done(due)
		}
		f.flushed_sigs = sigs
	}
	f.flushes++
	store_bg_exit(mut ms)
}

// store_bg_exit — the flusher's exit of the op-lock. cx-platform-store#222: under CX_COLD_STATS
// the exits that adopted a finished background seal (cx-platform-store#197 P5, store_jrun_op_adopt
// at the op's end: a flush of the seal's blobs and its install, still under the op-lock on this
// thread) are counted with the longest, beside the pass's own hold (p2b_tail, read before it)
fn store_bg_exit(mut ms MemStore) {
	if !g_wl_stat {
		store_lock_exit(mut ms)
		return
	}
	a0 := g_jrun_op_adopts
	t0 := time.sys_mono_now()
	store_lock_exit(mut ms)
	if g_jrun_op_adopts != a0 {
		store_213b_fx_note(time.sys_mono_now() - t0)
	}
}

// store_bg_flush_state — (the logs' bytes are all flushed, flushes made) for
// tests; (true, 0) when the store runs no flusher.
fn store_bg_flush_state(mut ms MemStore) (bool, u64) {
	if ms.bg_flush == unsafe { nil } {
		return true, 0
	}
	store_lock_enter(mut ms)
	f := ms.bg_flush
	r := store_bg_sigs(ms) == f.flushed_sigs
	n := f.flushes
	store_lock_exit(mut ms)
	return r, n
}

// store_zero_ahead_set — the active log's zeros ahead go on with the flusher that writes them, and
// off without it. CX_STORE_ZERO_AHEAD=0: off (A/B rows).
fn store_zero_ahead_set(mut ms MemStore, on bool) {
	if ms.obj_pack == unsafe { nil } || ms.read_only {
		return
	}
	use := on && os.getenv('CX_STORE_ZERO_AHEAD') != '0'
	store_lock_enter(mut ms)
	ms.obj_pack.set_map_ahead(use && os.getenv('CX_STORE_213_A') != '0')
	ms.obj_pack.set_zero_ahead(if use { cxstore.pack_active_reserve } else { i64(0) })
	store_lock_exit(mut ms)
}
