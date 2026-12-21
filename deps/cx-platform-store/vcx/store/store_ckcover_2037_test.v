module store

// cx-private#2037 P33X (addendum 17, cause 2): at durability `full` a
// checkpoint job's last file is synced plain and covered by the group-commit
// leader's next log F_FULLFSYNC (the #60 defer scope, store_ckpt_defer_ms)
// instead of its own: its own F_FULLFSYNC made each writer flush beside it
// wait for it at the device. Durability is the same: nothing names the job's
// files before a device flush begun after its last write has ended, an idle
// store gets the job's own flush within the defer time, and a kill while the
// job waits opens on the old checkpoint and the log.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

fn ckc_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_ckcover_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

// every test pins CX_2037_W1LEAN on: its checkpoint cadence (a quarter of the
// floor on a small store) gives the 3,200-append run its dozen jobs whatever
// the defaults (3 with it off)
fn ckc_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open ${root}') }
}

fn ckc_append(j cx.Node, i int) {
	ckc_append_at(j, i, 'full')
}

fn ckc_append_at(j cx.Node, i int, level string) {
	ev := (cx.parse('[put k="${i}" v="${'x'.repeat(200)}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w1')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string('w1')),
		cx.mk_entry('durability', cx.mk_string(level)),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}: ${err.msg()}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn ckc_read_all(root string, n int) {
	j := ckc_open(root)
	for seq in 1 .. n + 1 {
		r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq)), cx.mk_string('w1')]) or {
			panic('read ${seq}: ${err.msg()}')
		}
		assert !is_err_value(r), 'entry ${seq} of ${n} acknowledged, not read back: ${render_canonical(r)}'
	}
	journal_stdlib_builtin('journal-close', [j]) or {}
}

fn ckc_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

// append until the leader starts a checkpoint job; the job in flight (or nil)
fn ckc_until_job(j cx.Node, ms &MemStore, from int, max int) (int, &CkptJob) {
	f0 := stdatomic.load_u64(&g_freeze_n)
	mut n := from
	for n < from + max {
		n++
		ckc_append(j, n)
		if stdatomic.load_u64(&g_freeze_n) != f0 && ms.ckpt_job != unsafe { nil } {
			return n, ms.ckpt_job
		}
	}
	return n, unsafe { nil }
}

// (1) a 1-writer run of 3,200 appends: every checkpoint job's last flush is
// covered by the leader's log flush (no job makes an F_FULLFSYNC of its own,
// but one the writer's end leaves idle), and each job names its files only
// after a device flush begun after its last write has ended
fn test_a_full_writers_checkpoint_jobs_make_no_device_flush_of_their_own() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	w1 := w1lean_set(true)
	defer {
		w1lean_set(w1)
	}
	root := ckc_root('run')
	defer {
		os.rmdir_all(root) or {}
	}
	j := ckc_open(root)
	ms := ckc_store(j)
	assert ms.durability == .full
	f0 := stdatomic.load_u64(&g_freeze_n)
	c0 := cxstore.sync_count_covered()
	o0 := cxstore.sync_count_owned()
	n0 := stdatomic.load_u64(&g_ckpt_named)
	b0 := stdatomic.load_u64(&g_ckpt_named_bad)
	for i in 1 .. 3201 {
		ckc_append(j, i)
	}
	assert store_ckpt_defer_ms(ms) > 0, 'a full writer\'s checkpoint job waits ${store_ckpt_defer_ms(ms)} ms for a covering flush'
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
	jobs := stdatomic.load_u64(&g_freeze_n) - f0
	covered := cxstore.sync_count_covered() - c0
	owned := cxstore.sync_count_owned() - o0
	named := stdatomic.load_u64(&g_ckpt_named) - n0
	bad := stdatomic.load_u64(&g_ckpt_named_bad) - b0
	os.write_file(os.join_path(os.temp_dir(), 'cx_ckcover_run.txt'), 'jobs=${jobs} covered=${covered} owned=${owned} named=${named} bad=${bad}\n') or {}
	assert jobs >= 4, 'too few checkpoint jobs to read (${jobs})'
	assert covered + owned == jobs, '${jobs} jobs: ${covered} last flushes covered + ${owned} their own'
	assert owned <= 1, '${owned} of ${jobs} jobs made their own F_FULLFSYNC beside a writer flushing every append'
	assert named == jobs, '${named} of ${jobs} jobs named their files'
	assert bad == 0, '${bad} jobs named their files before a device flush begun after their last write ended'
	ckc_read_all(root, 3200)
}

// (2) an idle store (nothing appended after the job's writes) still gets the
// job's own flush, within the defer time; nothing is named before it
fn test_an_idle_full_store_gets_the_jobs_own_flush_within_the_defer_time() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	w1 := w1lean_set(true)
	defer {
		w1lean_set(w1)
	}
	root := ckc_root('idle')
	defer {
		os.rmdir_all(root) or {}
	}
	old := g_ckpt_cover_ms
	g_ckpt_cover_ms = 300
	defer {
		g_ckpt_cover_ms = old
	}
	j := ckc_open(root)
	ms := ckc_store(j)
	o0 := cxstore.sync_count_owned()
	c0 := cxstore.sync_count_covered()
	b0 := stdatomic.load_u64(&g_ckpt_named_bad)
	n, job := ckc_until_job(j, ms, 0, 3000)
	assert job != unsafe { nil }, 'no checkpoint job in ${n} appends'
	t0 := time.sys_mono_now()
	assert job.defer_ms == 300
	for stdatomic.load_u64(&job.done) == 0 {
		assert (time.sys_mono_now() - t0) / 1000000 < 2000, 'the idle job never finished'
		time.sleep(time.millisecond)
	}
	el := (time.sys_mono_now() - t0) / 1000000
	assert job.err == '', job.err
	assert job.n_full == 1
	assert cxstore.sync_count_owned() - o0 == 1, 'the idle job made ${cxstore.sync_count_owned() - o0} flushes of its own'
	assert cxstore.sync_count_covered() - c0 == 0
	assert el < 300 + 500, 'the idle job took ${el} ms (defer 300)'
	assert stdatomic.load_u64(&g_ckpt_named_bad) == b0
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
	ckc_read_all(root, n)
}

// (3) crash order: the files as they stand while the job waits for its
// covering flush (its images synced plain, nothing named) open on the old
// checkpoint and the log — every acknowledged append reads back
fn test_a_kill_while_the_job_waits_opens_on_the_old_checkpoint_and_the_log() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !macos {
		return
	}
	caps_set_all()
	w1 := w1lean_set(true)
	defer {
		w1lean_set(w1)
	}
	root := ckc_root('kill')
	snap := ckc_root('killsnap')
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(snap) or {}
	}
	old := g_ckpt_cover_ms
	g_ckpt_cover_ms = 3000
	defer {
		g_ckpt_cover_ms = old
	}
	j := ckc_open(root)
	ms := ckc_store(j)
	n, job := ckc_until_job(j, ms, 0, 3000)
	assert job != unsafe { nil }, 'no checkpoint job in ${n} appends'
	t0 := time.sys_mono_now()
	for cxstore.sync_deferred_waiting() == 0 && stdatomic.load_u64(&job.done) == 0 {
		assert (time.sys_mono_now() - t0) / 1000000 < 2500, 'the job never waited for a covering flush'
		time.sleep(500 * time.microsecond)
	}
	assert stdatomic.load_u64(&job.done) == 0, 'the job finished before it waited'
	man := os.read_file(os.join_path(root, cxpack_manifest)) or { '' }
	os.cp_all(root, snap, true) or { panic('snapshot: ${err.msg()}') }
	assert stdatomic.load_u64(&job.done) == 0, 'the job finished while the snapshot was taken: not a kill inside its wait'
	for p in job.fresh {
		assert !man.contains(os.base(p)), 'the manifest names ${os.base(p)} before the covering flush'
	}
	os.rm(os.join_path(snap, '.cxstore-lock')) or {}
	ckc_read_all(snap, n)
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
	ckc_read_all(root, n)
}

// (4) a `full` store whose commits ask `none` makes no log flush to wait for:
// its checkpoint jobs flush for themselves at once, as before (a job left in
// flight for the whole wait cost store_wl_onetake_2037's first touch a take)
fn test_a_store_whose_commits_ask_none_does_not_wait_for_a_flush() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	w1 := w1lean_set(true)
	defer {
		w1lean_set(w1)
	}
	root := ckc_root('none')
	defer {
		os.rmdir_all(root) or {}
	}
	j := ckc_open(root)
	ms := ckc_store(j)
	assert ms.durability == .full
	f0 := stdatomic.load_u64(&g_freeze_n)
	mut n := 0
	for n < 3000 && stdatomic.load_u64(&g_freeze_n) - f0 < 2 {
		n++
		ckc_append_at(j, n, 'none')
		if ms.ckpt_job != unsafe { nil } {
			assert ms.ckpt_job.defer_ms == 0, 'a job of a store committing at none waits ${ms.ckpt_job.defer_ms} ms'
		}
	}
	assert stdatomic.load_u64(&g_freeze_n) - f0 >= 2, 'no checkpoint job in ${n} appends at none'
	assert store_ckpt_defer_ms(ms) == 0
	// one commit at full: the next job waits for the leader's flush again
	ckc_append(j, n + 1)
	$if macos {
		assert store_ckpt_defer_ms(ms) > 0
	}
	journal_stdlib_builtin('journal-close', [j]) or { panic('close') }
	ckc_read_all(root, n + 1)
}
