module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

// cx-platform-store#60 (store.md §10.1, "One device flush an interval"): at
// `background` a store's background jobs (a seal, a checkpoint, a fold) make
// no device flush of their own: the flusher's next pass makes the one device
// flush that puts their files on media with the logs' bytes, and the job
// finishes then. A job nobody's pass covers flushes for itself after two
// intervals; a job the op-lock's holder waits on flushes at once. Each
// F_FULLFSYNC holds every other write to the file system behind it for its
// few milliseconds: with four writers the writes over 0.8 ms came with every
// checkpoint, fold and seal as well as every pass (2,048 puts a checkpoint;
// box-p-swi3: 30 to 39 a writer of 2,500, bar p99 0.8 ms).

fn bjf_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_bjf_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn bjf_open(root string, interval string) cx.Node {
	h := store_stdlib_builtin('store-open-opts', [cx.mk_string('file://${root}'),
		cx.mk_map([sw_kv('durability', cx.mk_string('background')),
			sw_kv('flush-interval-ms', cx.mk_string(interval))])]) or { panic('open') }
	assert !is_err_value(h), 'open at background: ${render_canonical(h)}'
	return h
}

// n documents in one put-docs call, each under an alias
fn bjf_put(h cx.Node, tag string, n int) []cx.Node {
	mut docs := []cx.Node{}
	mut names := []cx.Node{}
	for i in 0 .. n {
		d := cx.parse('[like tag="${tag}" i="${i}"]') or { panic(err) }
		docs << d.elements[0]
		names << cx.mk_string('${tag}/${i}')
	}
	r := store_stdlib_builtin('store-put-docs', [h, store_seq(docs),
		cx.mk_map([sw_kv('aliases', store_seq(names))])]) or { panic('put-docs') }
	assert !is_err_value(r), 'put-docs ${tag}: ${render_canonical(r)}'
	return names
}

// the device flushes a `full` level makes on this OS
fn bjf_flushes() u64 {
	$if macos {
		return cxstore.sync_count_full()
	} $else {
		return cxstore.sync_count_fsync()
	}
}

fn bjf_wait_done(job &CkptJob, ms_max int) bool {
	t0 := time.sys_mono_now()
	for stdatomic.load_u64(&job.done) == 0 {
		if (time.sys_mono_now() - t0) / 1000000 > ms_max {
			return false
		}
		time.sleep(500 * time.microsecond)
	}
	return true
}

// bjf_wait_parked — until the job waits for a covering device flush (it is
// in cxstore.sync_full_covered: the only deferred waiter of this test) or has
// finished: (seen, the mono time of the last read before the one that saw it —
// the job began to wait after that instant); seen false at ms_max
fn bjf_wait_parked(job &CkptJob, ms_max int) (bool, i64) {
	t0 := time.sys_mono_now()
	mut prev := t0
	for {
		now := time.sys_mono_now()
		if cxstore.sync_deferred_waiting() != 0 || stdatomic.load_u64(&job.done) != 0 {
			return true, prev
		}
		if (now - t0) / 1000000 > ms_max {
			return false, prev
		}
		prev = now
		time.sleep(200 * time.microsecond)
	}
	return false, prev
}

// bjf_join — a join under the op-lock (store_ckpt_join), on its own thread
fn bjf_join(mut ms MemStore) {
	store_lock_enter(mut ms)
	store_ckpt_join(mut ms)
	store_lock_exit(mut ms)
}

fn test_a_background_job_is_covered_by_the_flushers_pass() {
	$if !macos {
		return
	}
	caps_set_all()
	root := bjf_root('cover')
	defer {
		stdatomic.store_u64(&g_ckpt_gate, 0)
		os.rmdir_all(root) or {}
	}
	// an interval the test never reaches: every pass below is the test's own
	h := bjf_open(root, '10000')
	mut ms := store_for_guard(h) or { panic('no store') }
	mut f := ms.bg_flush
	assert store_job_defer_ms(ms) == 500, 'a background store\'s jobs wait ${store_job_defer_ms(ms)} ms'
	bjf_put(h, 'first', 2)
	store_bg_flush_once(mut ms, mut f)
	// a put-docs past the checkpoint floor starts the refs checkpoint as a job
	ms.refs_floor = 12
	g0 := bjf_flushes()
	// a job whose own wait ran out is counted owned (cxstore.sync_full_covered);
	// a job that opened no wait is not — what tells a stopped process from a
	// job that never waited for the flusher
	own0 := cxstore.sync_count_owned()
	cov0 := cxstore.sync_count_covered()
	mut names := bjf_put(h, 'a', 20)
	job := ms.ckpt_job
	assert job != unsafe { nil }, 'the put-docs started no background checkpoint'
	assert job.defer_ms == 500
	// cx-platform-store#162: the read waits for the job to wait for a covering
	// device flush (the event), not 120 ms — under file-system load the job was
	// still writing its files then (sync_deferred_waiting 0)
	t_put := time.sys_mono_now()
	seen0, t_before0 := bjf_wait_parked(job, 20000)
	assert seen0, 'the checkpoint job neither waited for a covering flush nor finished in 20 s'
	if stdatomic.load_u64(&job.done) != 0 {
		// finished unseen: it waited out its whole wait with no pass, so this
		// thread did not read for that long (a box that pauses builds for a
		// timed row) — the job flushed for itself, as it must; nothing to read
		el := (time.sys_mono_now() - t_put) / 1000000
		assert el >= job.defer_ms, 'the checkpoint job finished ${el} ms after the put with no pass and no wait seen'
		assert cxstore.sync_count_owned() == own0 + 1, 'the checkpoint job finished unseen without its wait running out (owned +${cxstore.sync_count_owned() - own0})'
		eprintln('store_bg_job_flush_60_test: stopped for ${el} ms beside a ${job.defer_ms} ms wait; the covered-job read is skipped')
		store_stdlib_builtin('store-close', [h]) or { panic('close') }
		return
	}
	assert bjf_flushes() == g0, 'a background store\'s checkpoint job made ${bjf_flushes() - g0} device flush(es) of its own before the flusher\'s pass'
	// the pass: one device flush, the logs' bytes and the job's files
	o0 := cxstore.sync_count_owned()
	store_bg_flush_once(mut ms, mut f)
	gap0 := (time.sys_mono_now() - t_before0) / 1000000
	n_pass := bjf_flushes() - g0
	assert bjf_wait_done(job, 20000), 'the pass\'s device flush did not finish the job'
	if cxstore.sync_count_owned() > o0 {
		// the job's own wait ran out before the pass's device flush: only when
		// the process was stopped across it (the job began to wait at most
		// `gap0` ms before the pass returned)
		assert gap0 >= job.defer_ms, 'the waiting job flushed for itself though the pass came within ${gap0} ms of its ${job.defer_ms} ms wait: the pass did not cover it'
		eprintln('store_bg_job_flush_60_test: stopped ${gap0} ms beside a ${job.defer_ms} ms wait; the covered-job read is skipped')
		store_stdlib_builtin('store-close', [h]) or { panic('close') }
		return
	}
	assert n_pass == 1, 'the pass made ${n_pass} device flushes'
	assert cxstore.sync_count_covered() == cov0 + 1 && cxstore.sync_count_owned() == own0, 'the covered job: covered +${cxstore.sync_count_covered() - cov0}, owned +${cxstore.sync_count_owned() - own0}'
	assert job.err == '', job.err
	assert bjf_flushes() == g0 + 1, 'the covered job made a device flush as well'
	assert job.n_full == 1, 'the job\'s last file was not flushed `full` (n_full ${job.n_full})'
	// the next commit adopts it; a pass with no log bytes past the last one
	// still makes the device flush a waiting job needs. cx-platform-store#162:
	// the job is held at its start (g_ckpt_gate) until the pass has flushed
	// the put's bytes, so that pass cannot cover it; the no-log-bytes pass
	// then runs once the job waits for a covering flush — the event, read by
	// sync_deferred_waiting — not after a fixed 60 ms (under load the job was
	// still writing its files then, the pass saw nothing owed and made none)
	stdatomic.store_u64(&g_ckpt_gate, 1)
	names << bjf_put(h, 'b', 20)
	assert ms.ckpt_job != unsafe { nil } && voidptr(ms.ckpt_job) != voidptr(job), 'the second checkpoint did not start'
	job2 := ms.ckpt_job
	store_bg_flush_once(mut ms, mut f) // the put's bytes; the job is held at its start
	assert stdatomic.load_u64(&job2.done) == 0, 'the job held at its start finished'
	ok, _ := store_bg_flush_state(mut ms)
	assert ok, 'the logs hold unflushed bytes after a pass'
	// nothing owed and nobody waiting (the job is held at its start): a pass makes no flush
	gh := bjf_flushes()
	store_bg_flush_once(mut ms, mut f)
	assert bjf_flushes() == gh, 'a pass with no log bytes and no job waiting made ${bjf_flushes() - gh} device flushes'
	g1 := bjf_flushes()
	own1 := cxstore.sync_count_owned()
	cov1 := cxstore.sync_count_covered()
	stdatomic.store_u64(&g_ckpt_gate, 0)
	t_rel := time.sys_mono_now()
	seen, t_before := bjf_wait_parked(job2, 20000)
	assert seen, 'the released job neither waited for a covering flush nor finished in 20 s'
	if stdatomic.load_u64(&job2.done) == 0 {
		o1 := cxstore.sync_count_owned()
		store_bg_flush_once(mut ms, mut f)
		gap := (time.sys_mono_now() - t_before) / 1000000
		assert bjf_wait_done(job2, 20000), 'the pass made for a waiting job did not finish it'
		if cxstore.sync_count_owned() > o1 {
			// the job's own wait ran out before the pass's device flush: only
			// when the process was stopped across it (the job began to wait at
			// most `gap` ms before the pass returned) — then it flushed for
			// itself, as it must, and there is nothing to read here
			assert gap >= job2.defer_ms, 'the waiting job flushed for itself though the pass came within ${gap} ms of its ${job2.defer_ms} ms wait: the pass did not cover it'
			eprintln('store_bg_job_flush_60_test: stopped ${gap} ms beside a ${job2.defer_ms} ms wait; the no-log-bytes pass read is skipped')
		} else {
			assert bjf_flushes() == g1 + 1, 'a pass with a job waiting and no log bytes made ${bjf_flushes() - g1} device flushes'
			assert cxstore.sync_count_covered() == cov1 + 1 && cxstore.sync_count_owned() == own1, 'the covered job2: covered +${cxstore.sync_count_covered() - cov1}, owned +${cxstore.sync_count_owned() - own1}'
		}
	} else {
		// finished unseen: it waited out its whole wait with no pass, so this
		// thread did not read for that long
		el := (time.sys_mono_now() - t_rel) / 1000000
		assert el >= job2.defer_ms, 'the released job finished ${el} ms after its release with no pass and no wait seen'
		assert cxstore.sync_count_owned() == own1 + 1, 'the released job finished unseen without its wait running out (owned +${cxstore.sync_count_owned() - own1})'
		eprintln('store_bg_job_flush_60_test: stopped ${el} ms beside a ${job2.defer_ms} ms wait; the no-log-bytes pass read is skipped')
	}
	assert job2.err == '', job2.err
	// a join under the op-lock never waits for a pass: the job flushes itself.
	// cx-platform-store#162: the join is made once the job waits for its
	// covering flush, and what is read is how long the job stays in that wait
	// after the join begins — not the join's whole time, which under
	// file-system load is the job's own file writes (769 ms on box-d3 with
	// four F_FULLFSYNC writers, the wait itself not among them)
	own3 := cxstore.sync_count_owned()
	names << bjf_put(h, 'c', 20)
	if ms.ckpt_job != unsafe { nil } {
		job3 := ms.ckpt_job
		t_put3 := time.sys_mono_now()
		seen3, t_before3 := bjf_wait_parked(job3, 20000)
		assert seen3, 'the third checkpoint job neither waited for a covering flush nor finished in 20 s'
		if stdatomic.load_u64(&job3.done) != 0 {
			el3 := (time.sys_mono_now() - t_put3) / 1000000
			assert el3 >= job3.defer_ms, 'the third checkpoint job finished ${el3} ms after the put with no pass and no wait seen'
			assert cxstore.sync_count_owned() == own3 + 1, 'the third checkpoint job finished unseen without its wait running out (owned +${cxstore.sync_count_owned() - own3})'
			eprintln('store_bg_job_flush_60_test: stopped for ${el3} ms beside a ${job3.defer_ms} ms wait; the join read is skipped')
		} else {
			g2 := bjf_flushes()
			t0 := time.sys_mono_now()
			th := spawn bjf_join(mut ms)
			for cxstore.sync_deferred_waiting() != 0 && stdatomic.load_u64(&job3.done) == 0 {
				if (time.sys_mono_now() - t0) / 1000000 > 20000 {
					break
				}
				time.sleep(200 * time.microsecond)
			}
			left := (time.sys_mono_now() - t0) / 1000000
			th.wait()
			late := (t0 - t_before3) / 1000000
			if late >= job3.defer_ms - 100 {
				// this thread was stopped between seeing the wait and the join:
				// the job's own wait may have run out first — nothing to read
				eprintln('store_bg_job_flush_60_test: stopped ${late} ms beside a ${job3.defer_ms} ms wait; the join read is skipped')
			} else {
				// the job began to wait at most `late` ms before the join: a join
				// that does not hurry it leaves it there for the rest of its wait
				assert late + left < job3.defer_ms, 'a join left the job in its wait for the flusher ${left} ms (it had waited up to ${late} ms of ${job3.defer_ms})'
			}
			assert job3.err == '' && bjf_flushes() == g2 + 1, 'a joined job made ${bjf_flushes() - g2} device flushes'
		}
	}
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
	// every acknowledged write reads back
	h2 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	assert !is_err_value(h2), 'reopen: ${render_canonical(h2)}'
	for n in names {
		a := store_stdlib_builtin('store-get-alias', [h2, n]) or { panic('alias') }
		assert !is_err_value(a) && render_canonical(a) != 'null', 'alias ${render_canonical(n)} lost: ${render_canonical(a)}'
	}
	store_stdlib_builtin('store-close', [h2]) or { panic('close') }
}

fn test_a_job_of_a_store_at_another_level_flushes_for_itself() {
	caps_set_all()
	root := bjf_root('full')
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	mut ms := store_for_guard(h) or { panic('no store') }
	assert store_job_defer_ms(ms) == 0, 'a `full` store\'s jobs wait for a flusher it does not run'
	bjf_put(h, 'first', 2)
	ms.refs_floor = 12
	bjf_put(h, 'a', 20)
	if ms.ckpt_job != unsafe { nil } {
		job := ms.ckpt_job
		// cx-private#2037 P33X: a `full` store's checkpoint job waits for the
		// group-commit leader's next log flush (store_ckpt_defer_ms), not for
		// a flusher; with no commit after it, it flushes for itself in that time
		assert job.defer_ms == store_ckpt_defer_ms(ms)
		assert bjf_wait_done(job, 2000), 'a `full` store\'s checkpoint job waits'
		assert job.err == '' && job.n_full == 1
	}
	assert cxstore.sync_deferred_waiting() == 0
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
}
