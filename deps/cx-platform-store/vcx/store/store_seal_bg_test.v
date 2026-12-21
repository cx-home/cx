module store

import os
import time
import code { render_canonical }
import cx
import cxstore
import sync.stdatomic

// The active log seals off the commit path (cx-private#784 lever (2); store.md
// §10.1): the leader rotates the full log, a worker writes the segment and the
// manifest's records, the next flush adopts. Every object stays readable
// throughout, and a kill at any point of the seal reopens to the whole state
// with the seal finished.

fn sb_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_seal_bg_${tag}_${os.getpid()}')
}

fn sb_new(root string) &MemStore {
	return &MemStore{
		url:       'file://${root}'
		backend:   'cxpack'
		root:      root
		is_open:   true
		pack_seal: 12
		bg_ckpt:   true
	}
}

fn sb_open(root string) &MemStore {
	mut ms := &MemStore{
		url:       'file://${root}'
		backend:   'cxpack'
		root:      root
		is_open:   true
		pack_seal: 12
	}
	store_cxpack_load(mut ms) or { panic('reopen ${root}: ${err.msg()}') }
	return ms
}

// sb_put writes one doc and names it by an alias, one flush.
fn sb_put(mut ms MemStore, i int) string {
	doc := cx.parse('[e [n ${i}] [p "sha2-256:${'0'.repeat(63)}${i % 10}"]]') or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
	store_alias_set_local(mut ms, 'e/${i}', h)
	store_alias_set_local(mut ms, 'head', h)
	store_cxpack_flush(mut ms) or { panic('flush ${i}: ${err.msg()}') }
	return h
}

fn sb_check(ms &MemStore, hs []string) {
	for i, h in hs {
		assert store_doc_present(ms, h), 'doc ${i}'
		txt := store_doc_text(ms, h) or { panic('doc ${i}: ${err.msg()}') }
		assert txt.contains('[n ${i}]')
		assert (store_alias(ms, 'e/${i}') or { '' }) == h, 'alias e/${i}'
	}
	assert (store_alias(ms, 'head') or { '' }) == hs.last()
}

fn sb_copy(src string, dst string) {
	os.rmdir_all(dst) or {}
	os.mkdir_all(dst) or { panic(err) }
	for f in os.ls(src) or { panic(err) } {
		if f.ends_with('.tmp') || f == '.cxstore-lock' {
			continue
		}
		os.cp(os.join_path(src, f), os.join_path(dst, f)) or { panic(err) }
	}
}

fn test_a_full_log_seals_in_the_background_and_reads_through() {
	root := sb_root('flow')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := sb_new(root)
	mut hs := []string{}
	mut seen_job := false
	for i in 0 .. 40 {
		hs << sb_put(mut ms, i)
		if ms.seal_job != unsafe { nil } {
			seen_job = true
			// every object reads through while the seal is in flight
			sb_check(ms, hs)
		}
	}
	assert seen_job, 'a full log seals through a worker'
	store_seal_join(mut ms) or { panic(err) }
	assert !os.exists(os.join_path(root, '.cxpack-sealing')), 'the adoption removes the sealing log'
	mut segs := 0
	for f in os.ls(root) or { [] } {
		if f.starts_with('store-') && f.ends_with('.cxpack') {
			segs++
		}
	}
	assert segs > 0
	sb_check(ms, hs)
	mut r := sb_open(root)
	sb_check(r, hs)
}

// A kill at each point of a seal: after the rotation, after the segment's temp
// file and the manifest's records, after the segment's rename — each copy of
// the directory reopens whole, finishes the seal, and takes writes.
fn test_a_seal_cut_short_at_any_point_reopens_whole() {
	root := sb_root('kill')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := sb_new(root)
	ms.bg_ckpt = false // seals here are driven by hand
	mut hs := []string{}
	for i in 0 .. 5 {
		hs << sb_put(mut ms, i)
	}
	mp := os.join_path(root, cxpack_manifest)
	spec := ms.obj_pack.seal_rotate() or { panic(err) }
	assert os.exists(spec.path)
	// a write after the rotation lands in the fresh log
	hs << sb_put(mut ms, 5)
	mut cuts := []string{}
	cut1 := sb_root('kill1')
	sb_copy(root, cut1)
	cuts << cut1
	mut job := &SealJob{
		spec: spec
		mp:   mp
	}
	store_seal_work(mut job) or { panic(err) }
	cut2 := sb_root('kill2')
	sb_copy(root, cut2)
	cuts << cut2
	// the segment's temp file is copied as its final name: the rename landed
	cut3 := sb_root('kill3')
	sb_copy(root, cut3)
	os.cp(spec.tmp, os.join_path(cut3, os.file_name(spec.seg))) or { panic(err) }
	cuts << cut3
	defer {
		for c in cuts {
			os.rmdir_all(c) or {}
		}
	}
	for c in cuts {
		mut r := sb_open(c)
		sb_check(r, hs)
		assert !os.exists(os.join_path(c, '.cxpack-sealing')), '${c}: the open finishes the seal'
		mut more := hs.clone()
		more << sb_put(mut r, 6)
		mut r2 := sb_open(c)
		sb_check(r2, more)
	}
	// and the original finishes its own seal
	ms.obj_pack.seal_adopt(spec) or { panic(err) }
	mut r := sb_open(root)
	sb_check(r, hs)
}

fn test_a_second_full_log_waits_for_the_seal_in_flight() {
	root := sb_root('twice')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := sb_new(root)
	mut hs := []string{}
	mut seals := 0
	mut was := false
	for i in 0 .. 120 {
		hs << sb_put(mut ms, i)
		now := ms.seal_job != unsafe { nil }
		if now && !was {
			seals++
		}
		was = now
		if now && stdatomic.load_u64(&ms.seal_job.done) == 0 {
			time.sleep(time.millisecond)
		}
	}
	assert seals >= 2
	store_seal_join(mut ms) or { panic(err) }
	sb_check(ms, hs)
	mut r := sb_open(root)
	sb_check(r, hs)
}

// A batch the group-commit leader appended under a deferred sync, rotated out
// before the leader's fsync (its log closed by the rotation), is still flushed
// before it is acknowledged: the rotation syncs it to the drive and hands the
// leader the fresh log's descriptor, whose one `full` flush drains both
// (#784 W1). Before, take_sync_fd found no descriptor and answered -1.
fn test_a_rotation_hands_the_owed_flush_to_the_leader() {
	root := sb_root('owed')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := sb_new(root)
	mut hs := []string{}
	mut rotated := false
	hs << sb_put(mut ms, 0) // opens the log
	for i in 1 .. 40 {
		// no seal job runs while the flushes are counted (its own flushes
		// would race the counters)
		store_seal_join(mut ms) or { panic(err) }
		ms.obj_pack.set_defer_sync(true)
		hs << sb_put(mut ms, i)
		ms.obj_pack.set_defer_sync(false)
		started := ms.seal_job != unsafe { nil }
		store_seal_join(mut ms) or { panic(err) }
		fsync0 := cxstore.sync_count_fsync()
		full0 := cxstore.sync_count_full()
		fd := ms.obj_pack.take_sync_fd()
		if started {
			// this flush's batch went into the log the rotation sealed
			rotated = true
			assert fd >= 0, 'the rotation leaves the leader a log to flush'
		}
		if fd >= 0 {
			assert cxstore.active_log_fsync(fd, .full)
			// the owed flush is the platform's one `full` device flush:
			// F_FULLFSYNC on macOS, fsync elsewhere (durability.c.v;
			// cx-platform-store#70: Linux counts it as fsync, never full)
			$if macos {
				assert cxstore.sync_count_full() == full0 + 1
				assert cxstore.sync_count_fsync() == fsync0
			} $else {
				assert cxstore.sync_count_fsync() == fsync0 + 1
				assert cxstore.sync_count_full() == full0
			}
		}
	}
	assert rotated, 'a flush rotated the log'
	store_seal_join(mut ms) or { panic(err) }
	sb_check(ms, hs)
	mut r := sb_open(root)
	sb_check(r, hs)
}

// On the group-commit leader (ckpt_defer) a due checkpoint is only noted by the
// flush: the flush never waits for a seal in flight, and never freezes. The
// leader's store_gc_ckpt_freeze then waits the seal out (with the op-lock
// released) only past twice the floor, and freezes once no seal is in flight
// (#784 W1, W=64). Every state reads whole after each step and on a reopen.
fn test_the_leader_waits_for_a_seal_off_the_flush() {
	root := sb_root('ckdefer')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := sb_new(root)
	ms.refs_floor = 4
	mut hs := []string{}
	mut noted := 0
	mut froze := 0
	for i in 0 .. 160 {
		ms.ckpt_defer = true
		in_ckpt := ms.ckpt_job != unsafe { nil }
		hs << sb_put(mut ms, i)
		ms.ckpt_defer = false
		if !in_ckpt {
			assert ms.ckpt_job == unsafe { nil }, 'the flush itself never freezes on the leader'
		}
		if ms.ckpt_due {
			ms.ckpt_due = false
			noted++
			store_gc_ckpt_freeze(mut ms) or { panic('freeze ${i}: ${err.msg()}') }
			if ms.ckpt_job != unsafe { nil } {
				froze++
				assert ms.seal_job == unsafe { nil }, 'a freeze only with no seal in flight'
			} else if ms.seal_job == unsafe { nil } {
				assert !store_cxpack_refs_due(ms), 'no seal in flight and still due: the freeze ran'
			}
		}
		if i % 16 == 15 {
			store_ckpt_join(mut ms)
		}
	}
	assert noted > 0, 'a checkpoint came due on the leader'
	assert froze > 0, 'the leader froze a checkpoint'
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or { panic(err) }
	sb_check(ms, hs)
	mut r := sb_open(root)
	sb_check(r, hs)
}

// cx-platform-store#60: at `background` a rotation makes no device flush on
// the op-lock. The closed log's flush is its seal job's first step (a `full`
// one), and the fresh log is the spare the previous seal's job made with its
// header flushed, renamed into place. A kill between the rotation and the
// job reopens whole; so does one after the job.
fn test_a_background_rotation_makes_no_device_flush_under_the_lock() {
	$if windows {
		return
	}
	root := sb_root('bgrot')
	os.rmdir_all(root) or {}
	cut := sb_root('bgrot_cut')
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(cut) or {}
	}
	mut ms := sb_new(root)
	ms.bg_ckpt = false // seals here are driven by hand
	ms.durability = .background
	mut hs := []string{}
	for i in 0 .. 3 {
		hs << sb_put(mut ms, i)
	}
	ms.obj_pack.set_level(.background)
	mp := os.join_path(root, cxpack_manifest)
	spare := os.join_path(root, '.cxpack-spare')
	// the first rotation finds no spare; its job flushes the closed log and
	// leaves the spare the next rotation takes
	spec0 := ms.obj_pack.seal_rotate() or { panic(err) }
	assert spec0.flush_log, 'the rotation hands the closed log flush to its seal job'
	mut job0 := &SealJob{
		spec: spec0
		mp:   mp
	}
	f0 := cxstore.sync_count_full() + cxstore.sync_count_fsync()
	store_seal_work(mut job0) or { panic(err) }
	assert job0.log_done && cxstore.sync_count_full() + cxstore.sync_count_fsync() >= f0 + 1, 'the seal job flushes the closed log'
	assert job0.spare_ok && os.exists(spare), 'the seal job leaves a spare log'
	stdatomic.store_u64(&job0.done, 1)
	ms.seal_job = job0
	store_seal_join(mut ms) or { panic(err) }
	for i in 3 .. 6 {
		hs << sb_put(mut ms, i)
	}
	ms.obj_pack.set_level(.background)
	n0 := cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
	spec1 := ms.obj_pack.seal_rotate() or { panic(err) }
	n1 := cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
	assert n1 == n0, 'the rotation made ${n1 - n0} device flush(es) under the op-lock'
	assert !os.exists(spare), 'the rotation renames the spare into place'
	assert os.exists(spec1.path)
	// a write after the rotation lands in the fresh log; a kill now (the job
	// not yet run) reopens whole
	hs << sb_put(mut ms, 6)
	sb_copy(root, cut)
	mut r0 := sb_open(cut)
	sb_check(r0, hs)
	mut job1 := &SealJob{
		spec: spec1
		mp:   mp
	}
	store_seal_work(mut job1) or { panic(err) }
	assert job1.log_done
	stdatomic.store_u64(&job1.done, 1)
	ms.seal_job = job1
	store_seal_join(mut ms) or { panic(err) }
	assert !os.exists(os.join_path(root, '.cxpack-sealing')), 'the adoption removes the sealing log'
	hs << sb_put(mut ms, 7)
	mut r := sb_open(root)
	sb_check(r, hs)
}
