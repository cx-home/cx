@[has_globals]
module store

import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/213 piece B (DESIGN-213, design-store216a):
// a `background` commit of one laned journal record writes its record and answers. Its other
// commit steps — the group commit's ticket and lead, and the pack flush's checkpoint and seal
// polls, the background run seal's staging and install, the log's rotation — are what no reader
// needs before the device flush: the store's flusher makes them on its next pass, under the
// op-lock, before that pass's device flush (store_bg_settle). store.md §10.1 is unchanged: the
// commit is one write into the page cache before it answers, and the flusher's `full` flush
// covers it within flush_interval_ms.
//
// CX_STORE_213_B=0: off (every commit through the group commit, as before; A/B rows).

__global g_213b_mode = int(0)

// tests: the next n settles (store_bg_settle_steps) answer an error with nothing done; the settles
// the flusher could not make
__global g_213b_fail_settle = int(0)
__global g_213b_settle_fails = u64(0)

// the commits store_bg1_commit sent to the group commit because the log was due to rotate, and
// because the background seal in flight had finished (its install)
__global g_213b_due_gc = u64(0)
__global g_213b_job_gc = u64(0)
// the commits whose seal-now install was left to the next commit (the job finished during the write)
__global g_213b_late = u64(0)

// CX_STORE_213_B_GUARD (A/B reads of the guard): 0 none; 1 the log due to rotate; 2 that, and a
// finished background seal's install that brings the log due (default); 3 that, and every install
__global g_213b_guard = int(-1)

// under CX_COLD_STATS: the seal-now commits B made in the append's hold, by kind (0 the seal's
// start, 1 a finished seal's install): count, ns summed, the longest, and those that rotated the log
__global g_213b_sn_n0 = u64(0)
__global g_213b_sn_n1 = u64(0)
__global g_213b_sn_ns0 = u64(0)
__global g_213b_sn_ns1 = u64(0)
__global g_213b_sn_max0 = u64(0)
__global g_213b_sn_max1 = u64(0)
__global g_213b_sn_rot0 = u64(0)
__global g_213b_sn_rot1 = u64(0)

// under CX_COLD_STATS: the flusher's settles (store_bg_settle) — count, the longest, and those
// that installed a finished seal / rotated the log, with the longest of each
__global g_213b_fs_n = u64(0)
__global g_213b_fs_max = u64(0)
__global g_213b_fs_inst = u64(0)
__global g_213b_fs_inst_max = u64(0)
__global g_213b_fs_rot = u64(0)
__global g_213b_fs_rot_max = u64(0)
// https://github.com/cx-home/cx-platform-store/issues/222: the settles that left a rotating install owed
__global g_213b_fs_left = u64(0)
// and the flusher's exits of the op-lock that adopted a finished seal (store_bg_exit): count, the longest
__global g_213b_fx_n = u64(0)
__global g_213b_fx_max = u64(0)

fn store_213b_fx_note(ns u64) {
	g_213b_fx_n++
	if ns > g_213b_fx_max {
		g_213b_fx_max = ns
	}
}

fn store_213b_guard() int {
	if g_213b_guard < 0 {
		v := os.getenv('CX_STORE_213_B_GUARD')
		g_213b_guard = if v == '0' {
			0
		} else if v == '1' {
			1
		} else if v == '3' {
			3
		} else {
			2
		}
	}
	return g_213b_guard
}

// store_213b_seal_now_line — the seal-now commits B made in the append's hold (CX_COLD_STATS)
fn store_213b_seal_now_line() string {
	return ' bg1-seal-now start n=${g_213b_sn_n0} us=${g_213b_sn_ns0 / 1000} max-us=${g_213b_sn_max0 / 1000} rotated=${g_213b_sn_rot0}; install n=${g_213b_sn_n1} us=${g_213b_sn_ns1 / 1000} max-us=${g_213b_sn_max1 / 1000} rotated=${g_213b_sn_rot1}; guard=${store_213b_guard()} sent due=${g_213b_due_gc} install=${g_213b_job_gc} late=${g_213b_late}; flusher settles n=${g_213b_fs_n} max-us=${g_213b_fs_max / 1000} installs=${g_213b_fs_inst} max-us=${g_213b_fs_inst_max / 1000} rotated=${g_213b_fs_rot} max-us=${g_213b_fs_rot_max / 1000} left=${g_213b_fs_left}; flusher adopts n=${g_213b_fx_n} max-us=${g_213b_fx_max / 1000}'
}

fn store_213b_on() bool {
	if g_213b_mode == 0 {
		g_213b_mode = if os.getenv('CX_STORE_213_B') != '0' { 1 } else { 2 }
	}
	return g_213b_mode == 1
}

// store_bg1_commit — the outermost scope of a laned append on a cxpack store at `background`
// (the caller holds the scope and the op-lock once, `flush_hold` 1): when the scope staged one
// run record and nothing else, no group-commit batch is staged or in flight, and the store's
// flusher runs, the record is written to the active log here and the scope and the lock are let
// go (answers true). Any other shape answers false with nothing changed: the caller commits
// through store_flush_release_gc.
fn store_bg1_commit(mut ms MemStore) !bool {
	if !store_213b_on() {
		return false
	}
	lvl := if ms.next_set { ms.next_level } else { ms.durability }
	if lvl != .background || ms.durability != .background || ms.backend != 'cxpack'
		|| ms.read_only || ms.flush_hold != 1 || ms.lock_depth != 1
		|| ms.bg_flush == unsafe { nil } || ms.obj_pack == unsafe { nil } || ms.enc_key_id != ''
		|| ms.root == '' || !ms.manifest_made || ms.batch_frame || ms.held_recs.len > 0
		|| ms.lineage_pend.len > 0 || ms.ckpt_due || ms.close_sealing || ms.batch_noted
		|| ms.bg1_err != '' {
		return false
	}
	if !ms.obj_pack.active_on() || ms.obj_pack.pending_count() != 0
		|| ms.obj_pack.run_pending_count() != 1 || ms.obj_flushed != ms.obj_sink.len()
		|| !store_graph_delta_none(ms) {
		return false
	}
	// the log is due to rotate, or this commit's write brings it due (the checkpoint's
	// condition as store_jrun_seal_due has it): the commit goes through the group commit, as with
	// the switch off — its leader makes the rotation's flush outside the append's hold. Made here,
	// it was the whole store_cxpack_flush inside that hold: one commit of 16-21 ms a 200,000-emit
	// run against the off arm's 2.4-8.3 ms (design-store216d 09:40 ET 12-17, box-p b20.log)
	guard := store_213b_guard()
	// the background seal in flight, and whether it had finished, as this commit reads them: its
	// install is decided on this read (a job that finishes during the write is the next commit's)
	job_g := jrun_bg_get(ms)
	done_g := job_g != unsafe { nil } && stdatomic.load_u64(&job_g.done) != 0
	if guard >= 1 && store_213b_log_due(ms) {
		g_213b_due_gc++
		return false
	}
	if guard >= 2 {
		// a finished background seal is installed at this commit. When its blobs bring the log
		// due, the same flush seals the records appended while it ran and rotates the log
		// (store_jrun_seal_flushed): 19.8-24.8 ms in the append's hold a 200,000-emit run (box-p
		// c2.log, install rotated=1). The group commit's leader makes that flush
		if done_g && !job_g.staged && (guard >= 3 || store_213b_install_rotates(ms, job_g)) {
			g_213b_job_gc++
			return false
		}
	}
	if ms.gc_state != unsafe { nil } {
		// no batch staged past the last flush, none writing: the record is the log's next
		// append, as a leader of its own would make it
		mut g := ms.gc_state
		g.mu.@lock()
		idle := !g.flushing && g.queue.len == 0 && g.durable >= ms.gc_staged
		g.mu.unlock()
		if !idle {
			return false
		}
	}
	ms.next_set = false
	ms.flush_dirty = false
	store_set_flush_level(mut ms, .background)
	ms.obj_pack.flush_with_refs_lin('', '') or {
		store_set_flush_level(mut ms, ms.durability)
		ms.flush_hold = 0
		store_lock_exit(mut ms)
		return error('cxpack ${ms.root}: log append failed: ${err.msg()}')
	}
	store_set_flush_level(mut ms, ms.durability)
	mut now := store_bg1_seal_now(ms)
	if now && guard >= 2 && job_g != unsafe { nil } && !done_g {
		// the job finished during this commit's write: the guard did not read its install (one
		// that brought the log due was B's 21.8 ms hold, box-p c5.log on200d). The next commit
		// reads it, or the flusher's settle
		now = false
		g_213b_late++
	}
	if now {
		// the run seal acts at this commit, as at today's (its start when the log came due, the
		// install of a finished job): one more pass's appends before it changed where the seals
		// cut the log (journal_zero_ahead_213's census read 60.2 B a record, not 59.8)
		ms.bg1_owed = false
		kind := if jrun_bg_get(ms) == unsafe { nil } { 0 } else { 1 }
		t0 := if g_wl_stat { time.sys_mono_now() } else { u64(0) }
		gen0, _ := ms.obj_pack.active_refs_gen_n()
		store_bg_settle_steps(mut ms) or {
			ms.bg1_owed = true
			ms.bg1_err = err.msg()
			ms.flush_hold = 0
			store_lock_exit(mut ms)
			return error(err.msg())
		}
		if g_wl_stat {
			gen1, _ := ms.obj_pack.active_refs_gen_n()
			store_213b_sn_note(kind, time.sys_mono_now() - t0, gen1 != gen0)
		}
	} else {
		// the flusher's next pass makes the commit's other steps (store_bg_settle)
		ms.bg1_owed = true
	}
	ms.flush_hold = 0
	store_lock_exit(mut ms)
	return true
}

fn store_213b_sn_note(kind int, ns u64, rotated bool) {
	if kind == 0 {
		if rotated {
			g_213b_sn_rot0++
		}
		g_213b_sn_n0++
		g_213b_sn_ns0 += ns
		if ns > g_213b_sn_max0 {
			g_213b_sn_max0 = ns
		}
	} else {
		if rotated {
			g_213b_sn_rot1++
		}
		g_213b_sn_n1++
		g_213b_sn_ns1 += ns
		if ns > g_213b_sn_max1 {
			g_213b_sn_max1 = ns
		}
	}
}

// store_213b_log_due — the log is due to rotate, or the staged run records' write brings it due,
// and no checkpoint is in flight (with one, the flush waits for its adoption: store_cxpack_rotate_due)
fn store_213b_log_due(ms &MemStore) bool {
	return ms.ckpt_job == unsafe { nil } && ms.obj_pack.due_after_runs()
}

// store_213b_install_rotates — `job` has finished and is not staged, and its install brings the log
// due: the flush that installs it seals the rest and rotates the log (store_jrun_seal_flushed)
fn store_213b_install_rotates(ms &MemStore, job &JrunBgJob) bool {
	return job != unsafe { nil } && stdatomic.load_u64(&job.done) != 0 && !job.staged
		&& ms.ckpt_job == unsafe { nil } && store_213b_install_due(ms, job)
}

// store_213b_install_due — the finished job's run objects, staged with this commit, bring the
// active log due to rotate (a margin for the refs and catalog records the adoption writes beside
// them)
fn store_213b_install_due(ms &MemStore, job &JrunBgJob) bool {
	mut objs := 0
	for s in job.streams {
		for o in s.out {
			if o.keep == unsafe { nil } {
				objs++
			}
		}
	}
	return ms.obj_pack.due_after_with(objs + 2, job.blob_bytes + 64 * 1024)
}

// store_bg1_seal_now — the run seal acts at this commit: the log came due to seal with no job in
// flight (the job starts), or the job in flight finished (it is installed)
fn store_bg1_seal_now(ms &MemStore) bool {
	job := jrun_bg_get(ms)
	if job == unsafe { nil } {
		return store_jrun_seal_due(ms)
	}
	return stdatomic.load_u64(&job.done) != 0
}

fn store_213b_fs_note(ns u64, inst bool, rotated bool) {
	g_213b_fs_n++
	if ns > g_213b_fs_max {
		g_213b_fs_max = ns
	}
	if inst {
		g_213b_fs_inst++
		if ns > g_213b_fs_inst_max {
			g_213b_fs_inst_max = ns
		}
	}
	if rotated {
		g_213b_fs_rot++
		if ns > g_213b_fs_rot_max {
			g_213b_fs_rot_max = ns
		}
	}
}

// store_bg_settle — under the op-lock, on the flusher's pass (not at its stop: store_bg_flush_stop):
// the steps the commits store_bg1_commit wrote did not make, made once for all of them — a
// cxpack flush of the store (a finished background seal is installed, the next one started,
// the log rotated after it, the checkpoint and seal jobs polled, anything staged written), as a
// commit's own flush makes them past its write.
fn store_bg_settle(mut ms MemStore) ! {
	if !ms.bg1_owed {
		return
	}
	ms.bg1_owed = false
	if !ms.is_open || ms.obj_pack == unsafe { nil } {
		return
	}
	job0 := jrun_bg_get(ms)
	// https://github.com/cx-home/cx-platform-store/issues/222: a flush that rotates the log — the log
	// due, or a finished seal whose install brings it due — is not made on the flusher's thread
	// under the op-lock (box-p ds213a parts stats.err: `flusher settles … rotated=1 max-us=20567`,
	// the other 76 settles <= 0.41 ms). The steps stay owed: the next commit reads the same two
	// predicates in store_bg1_commit's guard and goes through the group commit, whose leader makes
	// them as with the switch off, or the close's joins take the job (store_bg_flush_stop). This
	// pass's device flush of the active log still runs (store_bg_flush_once), so the records the
	// commits wrote are covered within flush_interval_ms as before.
	if store_213b_log_due(ms) || store_213b_install_rotates(ms, job0) {
		ms.bg1_owed = true
		g_213b_fs_left++
		return
	}
	t0 := if g_wl_stat { time.sys_mono_now() } else { u64(0) }
	inst := job0 != unsafe { nil } && stdatomic.load_u64(&job0.done) != 0
	gen0, _ := ms.obj_pack.active_refs_gen_n()
	defer {
		if g_wl_stat && t0 != 0 && ms.obj_pack != unsafe { nil } {
			gen1, _ := ms.obj_pack.active_refs_gen_n()
			store_213b_fs_note(time.sys_mono_now() - t0, inst, gen1 != gen0)
		}
	}
	store_bg_settle_steps(mut ms) or {
		// owed again: each pass tries them again. Until one makes them, no commit takes
		// store_bg1_commit (bg1_err): the next commit goes through the group commit, whose
		// leader makes the same flush and answers its error to that commit's caller, as with
		// the switch off
		ms.bg1_owed = true
		ms.bg1_err = err.msg()
		g_213b_settle_fails++
		return err
	}
	ms.bg1_err = ''
}

// store_bg_settle_steps — the flush a commit's own makes past its write (store_cxpack_flush: the
// run seal staged, installed and started, the log rotated after it, the jobs polled). No rotation
// of its own beside it: a second one, while the seal it started was in flight, joined that seal and
// wrote the log's refs to the manifest a second time (journal_zero_ahead_213: manifest 8,970 B
// against 4,485)
fn store_bg_settle_steps(mut ms MemStore) ! {
	if g_213b_fail_settle > 0 {
		g_213b_fail_settle--
		return error('injected settle failure (test seam)')
	}
	store_cxpack_flush(mut ms)!
}
