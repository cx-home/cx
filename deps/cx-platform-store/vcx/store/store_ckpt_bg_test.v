module store

import os
import time
import code { caps_set_all, render_canonical }
import cx
import sync.stdatomic

// cx-private#784 S2b: the refs checkpoint taken on the group-commit leader
// runs its image writes, merges and rebases off the op-lock
// (store_cxpack_ckpt_bg.v). The same random workload as the levels test —
// puts, deletes, re-puts, ref advances, alias sets, overrides and removals —
// with every flush allowed to start a background checkpoint, and writes
// landing while one is in flight: after every flush the refs read exactly as
// a plain model says; a reopen from the disk WHILE a job is in flight (the
// crash point: nothing renamed yet) reads the state of the last flush; after
// the join the manifest is a checkpoint header, the images it does not name
// are swept, and a reopen reads the same refs.

fn bg_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_store_ckptbg_${tag}_${os.getpid()}')
}

fn bg_new(root string) &MemStore {
	return &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
}

fn bg_put(mut ms MemStore, n int) string {
	doc := cx.parse('[entry [n ${n}]]') or { panic('parse') }
	c := render_canonical(doc.elements[0])
	h := cx.cx_text_hash(c) or { panic('hash') }
	store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
	return h
}

fn bg_check(ms &MemStore, m_order []string, m_root map[string][]u8, a_order []string, a_val map[string]string, what string) {
	assert store_root_keys(ms) == m_order, 'doc order ${what}'
	if store_alias_names(ms) != a_order {
		eprintln('DBG got=${store_alias_names(ms)}')
		eprintln('DBG want=${a_order}')
		for x in a_order {
			eprintln('DBG  ${x}: hot=${x in ms.aliases} inorder=${x in ms.alias_order} cdead=${x in ms.cold_alias_dead}')
		}
		mf := os.read_file(os.join_path(ms.root, cxpack_manifest)) or { '' }
		eprintln('DBG man=${mf}')
	}
	assert store_alias_names(ms) == a_order, 'alias order ${what}'
	for k in m_order {
		assert store_root(ms, k) or { []u8{} } == m_root[k], 'root of ${k} ${what}'
	}
	for n in a_order {
		assert store_alias(ms, n) or { '' } == a_val[n], 'alias ${n} ${what}'
	}
	assert store_root_count(ms) == m_order.len, 'doc count ${what}'
	assert store_alias_count(ms) == a_order.len, 'alias count ${what}'
}

fn test_background_checkpoint_keeps_the_refs_and_the_crash_order() {
	root := bg_root('refs')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := bg_new(root)
	ms.refs_floor = 12
	mut m_order := []string{}
	mut m_root := map[string][]u8{}
	mut a_order := []string{}
	mut a_val := map[string]string{}
	mut seed := u64(11)
	mut nput := 0
	for _ in 0 .. 400 {
		h := bg_put(mut ms, nput)
		nput++
		m_order << h
		m_root[h] = store_root(ms, h) or { panic('root') }
	}
	// the first checkpoint (no stack yet) runs in the background too (#784
	// W1: a synchronous base under the op-lock stalled every writer): the
	// freeze makes the one-level stack at once, and the job writes the base
	ms.bg_ckpt = true
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert store_ckpt_bg_ok(ms), 'a leader flush on the active log may checkpoint in the background'
	assert ms.cold != unsafe { nil } && ms.cold.levels.len == 1
	assert ms.ckpt_job != unsafe { nil }, 'the first checkpoint is a background job'
	assert ms.ckpt_job.full
	bg_check(ms, m_order, m_root, a_order, a_val, 'during the first job')
	// the crash point: a reopen while the first job is in flight reads the
	// manifest from before any checkpoint, and the log
	mut cr0 := bg_new(root)
	cr0.refs_floor = 12
	cr0.read_only = true
	store_cxpack_load(mut cr0) or { panic('reopen during the first job: ${err.msg()}') }
	bg_check(cr0, m_order, m_root, a_order, a_val, 'reopened during the first job')
	store_ckpt_join(mut ms)
	assert ms.ckpt_job == unsafe { nil }
	manifest0 := os.read_file(os.join_path(root, cxpack_manifest)) or { panic('manifest') }
	assert manifest0.starts_with(cxpack_refs_header + '\n')
	mut cr1 := bg_new(root)
	cr1.refs_floor = 12
	cr1.read_only = true
	store_cxpack_load(mut cr1) or { panic('reopen after the first job: ${err.msg()}') }
	bg_check(cr1, m_order, m_root, a_order, a_val, 'reopened after the first job')
	mut jobs := 0
	mut crash_checks := 0
	mut saw_rebase := false
	for flush in 0 .. 120 {
		for _ in 0 .. 25 {
			seed = seed * 6364136223846793005 + 1442695040888963407
			r := int((seed >> 33) % 100)
			if r < 40 || m_order.len < 4 {
				h := bg_put(mut ms, nput)
				nput++
				m_order << h
				m_root[h] = store_root(ms, h) or { panic('root') }
			} else if r < 52 {
				i := int((seed >> 13) % u64(m_order.len))
				h := m_order[i]
				if h.starts_with('ref/') {
					continue
				}
				store_delete_local(mut ms, h)
				m_order.delete(i)
				m_root.delete(h)
			} else if r < 60 {
				n := int((seed >> 17) % u64(nput))
				doc := cx.parse('[entry [n ${n}]]') or { panic('parse') }
				c := render_canonical(doc.elements[0])
				h := cx.cx_text_hash(c) or { panic('hash') }
				if h in m_root {
					continue
				}
				store_put_canonical(mut ms, h, c) or { panic('put: ${err.msg()}') }
				m_order << h
				m_root[h] = store_root(ms, h) or { panic('root') }
			} else if r < 72 {
				k := 'ref/${(seed >> 21) % 7}'
				src := m_order[int((seed >> 9) % u64(m_order.len))]
				rt := m_root[src] or { continue }
				store_ref_advance_local(mut ms, k, rt)
				if k !in m_root {
					m_order << k
				}
				m_root[k] = rt
			} else if r < 88 {
				n := 'tag/${(seed >> 23) % 30}'
				v := m_order[int((seed >> 7) % u64(m_order.len))]
				store_alias_set_local(mut ms, n, v)
				if n !in a_val {
					a_order << n
				}
				a_val[n] = v
			} else {
				n := 'tag/${(seed >> 23) % 30}'
				if store_alias_delete_local(mut ms, n) {
					a_order.delete(a_order.index(n))
					a_val.delete(n)
				}
			}
		}
		prev := voidptr(ms.ckpt_job)
		store_cxpack_flush(mut ms) or { panic('flush ${flush}: ${err.msg()}') }
		started := ms.ckpt_job != unsafe { nil } && voidptr(ms.ckpt_job) != prev
		if started {
			jobs++
			if ms.ckpt_job.full {
				saw_rebase = true
			}
		}
		// readers during a job read the frozen stack plus the hot tier
		bg_check(ms, m_order, m_root, a_order, a_val, 'after flush ${flush}')
		if flush % 3 == 0 {
			// the crash point: a reopen from the disk while the job is in
			// flight reads the state of this flush (old manifest + the log)
			mut cr := bg_new(root)
			cr.refs_floor = 12
			cr.read_only = true
			store_cxpack_load(mut cr) or { panic('reopen in flight ${flush}: ${err.msg()}') }
			bg_check(cr, m_order, m_root, a_order, a_val, 'reopened in flight at flush ${flush}')
			if ms.ckpt_job != unsafe { nil } {
				crash_checks++
			}
		}
		if flush % 7 == 0 {
			time.sleep(5 * time.millisecond) // let some jobs finish before the next flush
		}
	}
	assert jobs >= 5, 'flushes started background checkpoints (${jobs})'
	assert crash_checks >= 1
	assert saw_rebase, 'a background job folded the stack into a new base'
	store_ckpt_join(mut ms)
	assert ms.ckpt_job == unsafe { nil }
	for l in ms.cold.levels {
		assert !l.im.mem, 'after the join every level is mapped from its file'
	}
	bg_check(ms, m_order, m_root, a_order, a_val, 'after the join')
	manifest := os.read_file(os.join_path(root, cxpack_manifest)) or { panic('manifest') }
	assert manifest.starts_with(cxpack_refs_header + '\n')
	mut named := 0
	for e in os.ls(root) or { []string{} } {
		if e.starts_with(cxpack_refs_prefix) {
			assert e in ms.cold.names, 'an image no manifest names is swept (${e})'
			named++
		}
		assert !e.contains('.tmp.ckpt.'), 'no checkpoint temp is left (${e})'
	}
	assert named == ms.cold.levels.len
	mut ms2 := bg_new(root)
	ms2.refs_floor = 12
	store_cxpack_load(mut ms2) or { panic('reopen: ${err.msg()}') }
	bg_check(ms2, m_order, m_root, a_order, a_val, 'after the reopen')
	assert ms2.cold.levels.len == ms.cold.levels.len
}

// The synchronous path is unchanged where no leader asks for the background
// (a direct flush), and CX_STORE_CKPT_SYNC=1 forces it for a leader too.
fn test_background_checkpoint_only_on_the_leader() {
	root := bg_root('sync')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := bg_new(root)
	ms.refs_floor = 12
	mut n := 0
	for _ in 0 .. 50 {
		bg_put(mut ms, n)
		n++
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	for _ in 0 .. 10 {
		for _ in 0 .. 20 {
			bg_put(mut ms, n)
			n++
		}
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		assert ms.ckpt_job == unsafe { nil }, 'a direct flush checkpoints in place'
	}
	os.setenv('CX_STORE_CKPT_SYNC', '1', true)
	ms.bg_ckpt = true
	for _ in 0 .. 5 {
		for _ in 0 .. 20 {
			bg_put(mut ms, n)
			n++
		}
		store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
		assert ms.ckpt_job == unsafe { nil }, 'CX_STORE_CKPT_SYNC=1 keeps the leader synchronous'
	}
	os.unsetenv('CX_STORE_CKPT_SYNC')
}

// store.md §10.1, "One device flush per background job": a checkpoint job
// syncs each file it writes plain but its last, which it flushes `full` (on
// macOS that F_FULLFSYNC drains the drive's cache of every earlier one).
fn test_a_background_checkpoint_makes_one_full_flush() {
	root := bg_root('oneflush')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := bg_new(root)
	ms.refs_floor = 12
	mut n := 0
	for _ in 0 .. 20 {
		bg_put(mut ms, n)
		n++
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	ms.bg_ckpt = true
	mut jobs := []&CkptJob{}
	for flush in 0 .. 12 {
		for _ in 0 .. 20 {
			bg_put(mut ms, n)
			n++
		}
		prev := voidptr(ms.ckpt_job)
		store_cxpack_flush(mut ms) or { panic('flush ${flush}: ${err.msg()}') }
		if ms.ckpt_job != unsafe { nil } && voidptr(ms.ckpt_job) != prev {
			jobs << ms.ckpt_job
		}
		store_ckpt_join(mut ms)
	}
	assert jobs.len >= 3, 'flushes started background checkpoints (${jobs.len})'
	for j in jobs {
		assert j.err == ''
		assert j.n_full == 1, 'one full flush per job, its last file (${j.n_full})'
		assert j.n_image >= 1, 'the earlier files are synced plain (${j.n_image})'
	}
}

// store.md §10.1 (cx-platform-store#18): on a group-commit leader a
// checkpoint, never a compaction, clears the refs records an open would
// replay: a flush whose store has written more than twice its live refs plus
// 64 refs records since its last rewrite checkpoints off the commit path. Any
// other flush compacts at that count, as before; a reopen reads the same refs.
fn test_a_leader_clears_redundant_refs_records_by_checkpoint_not_compaction() {
	root := bg_root('redundant')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := bg_new(root)
	mut n := 0
	for _ in 0 .. 40 {
		bg_put(mut ms, n)
		n++
	}
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	keys := store_root_keys(ms)
	live := keys.len + 1
	// one alias rewritten on every flush: each flush adds a refs record and
	// leaves the one before it superseded, far past 2 × live + 64
	ms.bg_ckpt = true
	mut jobs := 0
	mut last := ''
	for i in 0 .. 600 {
		last = keys[i % keys.len]
		store_alias_set_local(mut ms, 'tag/hot', last)
		prev := voidptr(ms.ckpt_job)
		store_cxpack_flush(mut ms) or { panic('leader flush ${i}: ${err.msg()}') }
		if ms.ckpt_job != unsafe { nil } && voidptr(ms.ckpt_job) != prev {
			jobs++
			assert ms.log_records <= live + 1, 'the checkpoint restarts the count (${ms.log_records})'
		}
		store_ckpt_join(mut ms)
		assert ms.log_records <= 2 * live + 64 + 1, 'the records an open replays stay bounded (${ms.log_records} at flush ${i})'
	}
	assert ms.compactions == 0, 'the leader compacted ${ms.compactions} times for redundant refs records'
	assert jobs >= 3, 'the leader checkpointed instead (${jobs} jobs)'
	assert store_alias(ms, 'tag/hot') or { '' } == last
	assert store_root_count(ms) == keys.len
	// a reopen from the disk reads the same refs
	mut cr := bg_new(root)
	store_cxpack_load(mut cr) or { panic('reopen: ${err.msg()}') }
	assert store_alias(cr, 'tag/hot') or { '' } == last, 'the reopened alias'
	assert store_root_keys(cr) == keys, 'the reopened docs'
	// any other flush compacts at that count, as before
	ms.bg_ckpt = false
	for i in 0 .. 300 {
		last = keys[i % keys.len]
		store_alias_set_local(mut ms, 'tag/hot', last)
		store_cxpack_flush(mut ms) or { panic('direct flush ${i}: ${err.msg()}') }
	}
	assert ms.compactions >= 1, 'a direct flush still compacts past 2 × live + 64 (${ms.compactions})'
	assert store_alias(ms, 'tag/hot') or { '' } == last
}

// cx-platform-store#73: the crash window of a store's FIRST background
// checkpoint. The freeze adopts the one-level stack in memory at once, so
// every flush after it writes alias records with their names inline (N/Y,
// valid only past a checkpoint header); until the job is adopted the
// manifest on disk is still the one from before any checkpoint, with no
// header. A kill there (the bank's leaseholder kill -9 under
// store_group_test.v) reopened to CXER1120 "an inline alias record outside a
// checkpointed manifest" — the restarted daemon refused its own store. The
// job is held in flight deterministically (its done flag read back to 0
// after the worker finished: nothing renamed, as at a kill), an alias is set
// and removed and the store flushed, and the disk is reopened.
fn test_a_kill_during_the_first_background_checkpoint_reopens_with_aliases_set_since_the_freeze() {
	root := bg_root('firstalias')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := bg_new(root)
	ms.refs_floor = 12
	mut m_order := []string{}
	mut m_root := map[string][]u8{}
	for n in 0 .. 400 {
		h := bg_put(mut ms, n)
		m_order << h
		m_root[h] = store_root(ms, h) or { panic('root') }
	}
	ms.bg_ckpt = true
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.ckpt_job != unsafe { nil } && ms.ckpt_job.full, 'the first checkpoint is a background job'
	mut job := ms.ckpt_job
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	stdatomic.store_u64(&job.done, 0) // held in flight: the kill comes before its adoption
	store_alias_set_local(mut ms, 'tag/a', m_order[0])
	store_alias_set_local(mut ms, 'tag/b', m_order[1])
	store_cxpack_flush(mut ms) or { panic('flush after the freeze: ${err.msg()}') }
	store_alias_delete_local(mut ms, 'tag/b')
	store_cxpack_flush(mut ms) or { panic('second flush after the freeze: ${err.msg()}') }
	assert ms.ckpt_job != unsafe { nil }, 'the job is still in flight'
	manifest := os.read_file(os.join_path(root, cxpack_manifest)) or { panic('manifest') }
	if os.getenv('CX_2037_LEADIO') != '0' {
		// cx-private#2037 P24X: with CX_2037_LEADIO on (the default since the landing defaults; =0 off) the job renames its
		// manifest before the adopt — the new one is on disk at the kill, and
		// the reopen below is still whole (the log carries what it lacks;
		// test_a_kill_after_the_jobs_manifest_rename_reopens_whole)
		assert manifest.starts_with(cxpack_refs_header), 'with LEADIO the manifest on disk is the one the job renamed'
	} else {
		assert !manifest.starts_with(cxpack_refs_header), 'the manifest on disk is the one from before any checkpoint'
	}
	mut cr := bg_new(root)
	cr.refs_floor = 12
	cr.read_only = true
	store_cxpack_load(mut cr) or {
		assert false, 'a reopen at the kill point opens its own store: ${err.msg()}'
		return
	}
	bg_check(cr, m_order, m_root, ['tag/a'], {
		'tag/a': m_order[0]
	}, 'reopened at the kill point')
	stdatomic.store_u64(&job.done, 1)
	store_ckpt_join(mut ms)
	mut ms2 := bg_new(root)
	ms2.refs_floor = 12
	ms2.read_only = true
	store_cxpack_load(mut ms2) or { panic('reopen after the join: ${err.msg()}') }
	bg_check(ms2, m_order, m_root, ['tag/a'], {
		'tag/a': m_order[0]
	}, 'reopened after the join')
}

// cx-private#2037 P26X step 0 (design-private2037v 04:07): the LEADIO twin
// of test_a_kill_during_the_first_background_checkpoint_reopens_with_aliases_set_since_the_freeze
// — a kill AFTER the job's manifest rename and BEFORE the adopt, two flushes
// between (an alias set, an alias deleted): the manifest on disk is the new
// one and no flush appended to it, and a reopen at the kill point reads
// every acknowledged root and alias (the active log carries what the new
// manifest lacks)
fn test_a_kill_after_the_jobs_manifest_rename_reopens_whole() {
	os.setenv('CX_2037_LEADIO', '1', true)
	defer {
		os.unsetenv('CX_2037_LEADIO')
	}
	root := bg_root('ulrename')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut ms := bg_new(root)
	ms.refs_floor = 12
	mut m_order := []string{}
	mut m_root := map[string][]u8{}
	for n in 0 .. 400 {
		h := bg_put(mut ms, n)
		m_order << h
		m_root[h] = store_root(ms, h) or { panic('root') }
	}
	ms.bg_ckpt = true
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	assert ms.ckpt_job != unsafe { nil } && ms.ckpt_job.full, 'the first checkpoint is a background job'
	mut job := ms.ckpt_job
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	stdatomic.store_u64(&job.done, 0) // held in flight: the kill comes before its adoption
	assert job.ul && job.renamed, 'with LEADIO the job renamed the manifest itself (ul=${job.ul} renamed=${job.renamed} err=${job.err})'
	mp := os.join_path(root, cxpack_manifest)
	renamed := os.read_file(mp) or { panic('manifest') }
	assert renamed.starts_with(cxpack_refs_header), 'the manifest on disk is the new one the job renamed'
	store_alias_set_local(mut ms, 'tag/a', m_order[0])
	store_alias_set_local(mut ms, 'tag/b', m_order[1])
	store_cxpack_flush(mut ms) or { panic('flush after the rename: ${err.msg()}') }
	store_alias_delete_local(mut ms, 'tag/b')
	store_cxpack_flush(mut ms) or { panic('second flush after the rename: ${err.msg()}') }
	assert ms.ckpt_job != unsafe { nil }, 'the job is still in flight'
	at_kill := os.read_file(mp) or { panic('manifest') }
	eprintln('[p26x step0] manifest at rename ${renamed.len} B, at the kill ${at_kill.len} B, same=${at_kill == renamed}')
	assert at_kill == renamed, 'a flush between the rename and the adopt appended to the renamed manifest (${renamed.len} -> ${at_kill.len} B)'
	mut cr := bg_new(root)
	cr.refs_floor = 12
	cr.read_only = true
	store_cxpack_load(mut cr) or {
		assert false, 'a reopen at the kill point opens its own store: ${err.msg()}'
		return
	}
	bg_check(cr, m_order, m_root, ['tag/a'], {
		'tag/a': m_order[0]
	}, 'reopened at the kill point (after the rename)')
	stdatomic.store_u64(&job.done, 1)
	store_ckpt_join(mut ms)
	mut ms2 := bg_new(root)
	ms2.refs_floor = 12
	ms2.read_only = true
	store_cxpack_load(mut ms2) or { panic('reopen after the join: ${err.msg()}') }
	bg_check(ms2, m_order, m_root, ['tag/a'], {
		'tag/a': m_order[0]
	}, 'reopened after the join')
}

fn sc_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name} returned none') }
}

fn sc_ms(n cx.Node) &MemStore {
	id := store_handle_of(n) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn sc_put(h cx.Node, text string) string {
	r := sc_call('store-put-doc-text', [h, store_str(text)])
	if r.is_scalar_node() {
		return cx.scalar_value_str_public(r.scalar_node().value)
	}
	panic('put did not return a hash: ${r}')
}

// cx-private#2037 P26X step 0 (design-private2037v 04:37): with LEADIO the
// job renames TWO files — the manifest, then the log-riding lineage sidecar.
// A kill BETWEEN them (the new manifest and the OLD sidecar on disk, the
// job's sidecar a stray temp), two flushes after the renames: a reopen of
// that disk reads every root and alias, and its lineage as the synchronous
// order's kill between the same two renames reads it (both: the old
// sidecar's C record names the old refs top, so the lineage takes the slow
// path — a new boot, its heads from the live set; 27 of 29 acts counted)
fn test_a_kill_between_the_manifest_and_the_sidecar_renames_reopens_as_the_synchronous_order() {
	on := sc_kill_between_renames(true)
	// the same disk with the switch off: the adopt renames both under the
	// lock (the synchronous order) — LEADIO's job renames the two files back
	// to back as the adopt did, and a kill between them reopens alike
	off := sc_kill_between_renames(false)
	assert on == off, 'the kill reopens with LEADIO as without (trusted, acts, docs head): ${on} vs ${off}'
}

fn sc_kill_between_renames(on bool) string {
	caps_set_all()
	os.setenv('CX_2037_LEADIO', if on { '1' } else { '0' }, true)
	defer {
		os.unsetenv('CX_2037_LEADIO')
	}
	dir := bg_root(if on { 'ulside' } else { 'ulside-off' })
	kdir := dir + '-kill'
	os.rmdir_all(dir) or {}
	os.rmdir_all(kdir) or {}
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(kdir) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	mut ms := sc_ms(h)
	ms.refs_floor = 12
	ms.bg_ckpt = true
	mut docs := []string{}
	for i in 0 .. 20 {
		docs << sc_put(h, '[doc n=${i}]')
	}
	store_ckpt_join(mut ms)
	side := os.join_path(dir, store_lineage_name)
	old_side := os.read_file(side) or { panic('sidecar') }
	mut n := 20
	for ms.ckpt_job == unsafe { nil } && n < 80 {
		docs << sc_put(h, '[doc n=${n}]')
		n++
	}
	assert ms.ckpt_job != unsafe { nil }, 'a background checkpoint started'
	mut job := ms.ckpt_job
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(200 * time.microsecond)
	}
	if on {
		stdatomic.store_u64(&job.done, 0) // held in flight: the kill comes before its adoption
		assert job.ul && job.renamed, 'the job renamed the manifest (ul=${job.ul} renamed=${job.renamed} err=${job.err})'
		assert job.lin && job.rides && job.side_renamed, 'the job renamed the log-riding sidecar (lin=${job.lin} rides=${job.rides} side_renamed=${job.side_renamed})'
	} else {
		// off: the adopt renames the manifest, then the sidecar
		assert !job.ul
		store_ckpt_join(mut ms)
	}
	side_tmp := if job.side_tmp != '' { job.side_tmp } else { side + '.tmp.ckpt.${os.getpid()}' }
	new_side := os.read_file(side) or { panic('sidecar') }
	assert new_side != old_side, 'the job wrote a new sidecar'
	// two flushes after the renames: an alias set, a doc put and a doc deleted
	sc_call('store-set-alias', [h, store_str('tag'), store_str(docs[1])])
	docs << sc_put(h, '[doc n=${n}]')
	sc_call('store-delete-doc', [h, store_str(docs[2])])
	acts := store_adv_len(ms)
	boot := ms.feed_boot
	roots := store_root_count(ms)
	aliases := store_alias_count(ms)
	docs_head := store_adv_head(ms, 'docs')
	// the disk at the kill: the new manifest, the OLD sidecar, the job's sidecar a temp
	store_ckpt_sweep_wait(ms) // cx-private#2037 P32X: an adopt's file sweep runs on its own thread
	os.cp_all(dir, kdir, true) or { panic('copy: ${err.msg()}') }
	os.write_file(os.join_path(kdir, store_lineage_name), old_side) or { panic('old sidecar') }
	os.write_file(os.join_path(kdir, os.base(side_tmp)), new_side) or { panic('temp') }
	if on {
		stdatomic.store_u64(&job.done, 1)
		store_ckpt_join(mut ms)
	}
	sc_call('store-close', [h])
	h2 := store_open_impl('file://${kdir}', '', '', false, true, map[string]string{})
	ms2 := sc_ms(h2)
	eprintln('[p26x side] on=${on} acts live=${acts} reopened=${store_adv_len(ms2)} roots ${roots}/${store_root_count(ms2)} aliases ${aliases}/${store_alias_count(ms2)} docs-head ${docs_head}/${store_adv_head(ms2, 'docs')} boot-same=${ms2.feed_boot == boot}')
	// the lineage: trusted with every act once, or (the old sidecar's C record
	// names the refs top the old manifest had) the slow path's reseed — a new
	// boot, the heads from the live set — the same as the synchronous order
	// reads (the _off test); never a trusted lineage missing an act
	if ms2.feed_boot == boot {
		assert store_adv_len(ms2) == acts, 'every lineage act once: ${store_adv_len(ms2)} of ${acts}'
		assert store_adv_head(ms2, 'docs') == docs_head
	}
	res := '${ms2.feed_boot == boot} ${store_adv_len(ms2)} ${store_adv_head(ms2, 'docs')}'
	assert store_root_count(ms2) == roots, 'roots ${store_root_count(ms2)} of ${roots}'
	assert store_alias_count(ms2) == aliases
	assert store_alias(ms2, 'tag') or { '' } == docs[1]
	for i, d in docs {
		if i != 2 {
			assert (store_root(ms2, d) or { []u8{} }).len > 0, 'doc ${i} reopened'
		}
	}
	sc_call('store-close', [h2])
	return res
}
