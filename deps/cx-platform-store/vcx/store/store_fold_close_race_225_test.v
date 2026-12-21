module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/225 S1: a store's final close runs under its
// op-lock. A background fold worker commits under the op-lock (fold_commit -> reopen_packs), and
// reopen_packs indexes b.packs after a stat/open per path; a store-close through
// store_stdlib_builtin_inner held no lock, so its release (close_packs: b.packs = []) emptied the
// set in that window and the worker panicked: `array.get: index out of range (i,a.len):8, 0` in
// reopen_packs <- fold_commit <- store_cxpack_fold_worker (store_xsp_read_release_test, 1 of 6).
//
// The worker is held inside reopen_packs (the test-only pause, cxstore/reopen_pause.v) after it
// read the held set; the test thread then closes the store through store_stdlib_builtin_inner.
// RED (store f4d4108d): the close returns while the commit is still paused (the assert below), and
// the worker panics when it wakes. GREEN: the close waits for the commit, so it returns only after
// the pause ended, and the worker finds its packs.

const fcr_pause_ms = 400

fn fcr_put(h cx.Node, k int) {
	// the funnel, as a program's put: it takes the op-lock the worker's commit holds
	r := store_stdlib_builtin('store-put-doc-text', [h, store_str('[doc id=f${k:06} [body \'fold close race ${k} padding padding padding\']]')]) or {
		panic('put ${k} returned none')
	}
	assert !is_err_value(r), 'put ${k}: ${render_canonical(r)}'
}

fn test_a_final_close_waits_for_a_fold_commit_in_flight() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_fold_close_race_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := durability_apply(h, 'none') {
		panic('durability: ${render_canonical(e)}')
	}
	mut ms := store_for_guard(h) or { panic('no store behind the handle') }
	ms.refs_floor = 64
	ms.obj_pack.set_active_seal(32)
	// enough sealed segments that a fold keeps most of the set as it was (held packs, indexed)
	mut k := 0
	for k < 700 {
		fcr_put(h, k)
		k++
	}
	for stdatomic.load_u64(&ms.fold_running) != 0 {
		time.sleep(time.millisecond)
	}
	// the size-tiered fold can collapse the set to one pack: write on until two are held
	for tries := 0; ms.obj_pack.pack_count() < 2 && tries < 64; tries++ {
		for _ in 0 .. 32 {
			fcr_put(h, k)
			k++
		}
		for stdatomic.load_u64(&ms.fold_running) != 0 {
			time.sleep(time.millisecond)
		}
	}
	assert ms.obj_pack.pack_count() >= 2, 'the store holds ${ms.obj_pack.pack_count()} packs (the test needs a held set)'
	// the next reopen (the worker's commit) pauses once; writes until a fold starts, then none
	p0, r0 := cxstore.reopen_pause_counts()
	cxstore.reopen_pause_arm(fcr_pause_ms)
	mut paused := false
	for tries := 0; tries < 200 && !paused; tries++ {
		for stdatomic.load_u64(&ms.fold_running) == 0 && k < 200_000 {
			fcr_put(h, k)
			k++
		}
		until := time.sys_mono_now() + 5_000_000_000
		for time.sys_mono_now() < until {
			p, r := cxstore.reopen_pause_counts()
			if p > p0 && r == r0 {
				paused = true
				break
			}
			if p > p0 {
				break // the pause ran on this thread or ended unseen: re-arm, go again
			}
			if stdatomic.load_u64(&ms.fold_running) == 0 {
				break
			}
			time.sleep(50 * time.microsecond)
		}
		if !paused {
			p, _ := cxstore.reopen_pause_counts()
			if p > p0 {
				assert false, 'a reopen paused but not on the fold worker while the test watched (p=${p} r0=${r0})'
			}
		}
	}
	assert paused, 'no fold commit reached reopen_packs after ${k} puts'
	// the worker is inside reopen_packs with its held set read: the store's final close, through
	// the inner entry (the 26 test files' and store_rotation / the shred walk's close)
	store_stdlib_builtin_inner('store-close', [h]) or {}
	p1, r1 := cxstore.reopen_pause_counts()
	// the orphaned worker wakes and finishes before the directory goes (on the unlocked close it
	// panics here: array.get index out of range in reopen_packs, the run's rc 1)
	time.sleep((fcr_pause_ms + 100) * time.millisecond)
	store_fold_quiesce_root(ms.root)
	assert r1 == p1, 'the close returned while the fold commit was still in reopen_packs (paused ${p1 - p0}, resumed ${r1 - r0}): it took no op-lock'
	// the store opens again
	h2 := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h2), 'reopen: ${render_canonical(h2)}'
	eprintln('fold close race 225: ${k} puts, close after the pause (paused ${p1 - p0}, resumed ${r1 - r0})')
	store_stdlib_builtin_inner('store-close', [h2]) or {}
}
