// vtest retry: 0
module store

// journal_run_seal_bg_erased_186_test.v — https://github.com/cx-home/cx-platform-store/issues/186
//
// The background seal (journal_run_seal_bg.v) copied the store's whole erased set when its job
// began (dir.erased, dir.erased_at, dir.erased_keys cloned under the read lock): one seal's
// cost grew with the deletes ever made, not with the log it seals.
//   (1) SEAL-BG-186 (bar 1 + bar 3) — the same log of 200 laned records sealed by one
//       background job with 1,000 / 8,000 / 64,000 erased addresses in the store, none of them
//       in the log: the bytes the job allocated (the beginning thread's and the worker's) at
//       64,000 are at most 1.25x those at 1,000 (asserted), and its ms (begin to the worker's
//       end, middle of three rounds; printed). CX_S186_SIZES=a,b,c to change the sizes.
//   (2) bar 2 — a payload erased between the job's start and its commit reads erased after the
//       join, after the next seal and after a reopen; one erased before the start too, and
//       the other entries read as appended.
import code { caps_set_all, is_err_value, render_canonical }
import crypto.sha256
import cx
import os
import time

const s186_tenant = 'acme'

fn s186_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_s186_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn s186_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(s186_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn s186_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn s186_append(j cx.Node, i int) string {
	ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')),
		cx.mk_entry('durability', cx.mk_string('none'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r) && r.is_element(), 'append ${i}: ${render_canonical(r)}'
	return jrn_entry_attr(r.element(), 'payload')
}

fn s186_sid(j cx.Node) int {
	jj, _, _ := jrn_get_open(j)
	return jj.store_id
}

fn s186_ms(j cx.Node) &MemStore {
	return store_lookup(s186_sid(j)) or { panic('store') }
}

fn s186_delete(j cx.Node, addr string) string {
	r := store_stdlib_builtin('store-delete-doc', [jrn_store_handle(s186_sid(j)),
		cx.mk_string(addr)]) or { panic('delete') }
	return render_canonical(r)
}

// s186_hydrates — the entry at `seq` reads with its event
fn s186_hydrates(j cx.Node, seq int) bool {
	r := journal_stdlib_builtin('journal-read', [j, cx.mk_int(i64(seq))]) or { panic('read') }
	assert r.is_element(), 'read ${seq}: ${render_canonical(r)}'
	return jrn_entry_event(*r.element()).is_element()
}

// s186_addr — a payload address no record holds (the default hash, 64 hex digits)
fn s186_addr(i int) string {
	return '${cx.cx_default_hash_algo}:${sha256.hexhash('s186-${i}')}'
}

// s186_erase_n — n addresses erased in the store's directory (none of them in its log), as an
// erasure leaves them: the address, its filter key, where it stands in the default stream
fn s186_erase_n(j cx.Node, n int, on bool) {
	mut dir := jrn_run_dir(s186_sid(j), true)
	skey := jrn_run_key(s186_tenant, '')
	dir.mu.lock()
	for i in 0 .. n {
		a := s186_addr(i)
		if on {
			dir.erased_put(a)
			dir.erased_at[jrun_erase_key(a, skey)] = 1
		} else {
			dir.erased_drop(a)
			dir.erased_at.delete(jrun_erase_key(a, skey))
		}
	}
	dir.mu.unlock()
	if on {
		g_jrun_erased_n += u64(n)
	} else {
		g_jrun_erased_n -= u64(n)
	}
}

struct S186Seal {
	ms f64
	b  u64
}

// s186_seal — one background seal of a 200-record log with n erased addresses in the store
fn s186_seal(root string, n int, round int) S186Seal {
	url := 'file://${root}/s${n}r${round}'
	j := s186_open(url)
	for i in 1 .. 201 {
		s186_append(j, i)
	}
	s186_erase_n(j, n, true)
	mut ms := s186_ms(j)
	assert ms.obj_pack.run_log_base() >= 199, 'the log holds its runs before the seal'
	a0 := gc_thread_allocated()
	t0 := time.sys_mono_now()
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start (${n} erased)'
	began := gc_thread_allocated() - a0
	jrun_seal_bg_wait(ms)
	t1 := time.sys_mono_now()
	job := jrun_bg_get(ms)
	assert job != unsafe { nil } && job.err == '', 'the job failed: ${job.err}'
	out := S186Seal{
		ms: f64(t1 - t0) / 1e6
		b:  began + job.alloc
	}
	assert jrun_seal_bg_join(mut ms) or { panic(err) }, 'the background seal was not adopted'
	for s in [1, 100, 200] {
		assert s186_hydrates(j, s), 'seq ${s} reads its event after the seal (${n} erased, none in the log)'
	}
	s186_erase_n(j, n, false)
	s186_close(j)
	return out
}

fn test_a_background_seal_does_not_grow_with_the_erased_set_186() {
	root := s186_root('grow')
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case starts
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	env := os.getenv('CX_S186_SIZES')
	sizes := if env != '' { env.split(',').map(it.int()) } else { [1000, 8000, 64000] }
	mut bytes := []u64{}
	mut mss := []f64{}
	for n in sizes {
		mut rs := []S186Seal{}
		for r in 0 .. 3 {
			rs << s186_seal(root, n, r)
		}
		mut ms_ := rs.map(it.ms)
		ms_.sort()
		mut bs := rs.map(it.b)
		bs.sort()
		bytes << bs[1]
		mss << ms_[1]
		println('SEAL-BG-186: ${n} erased addresses (none in the log), one background seal of 200 records: ${ms_[1]:.3f} ms ${bs[1]} B (middle of 3; rounds ${rs.map('${it.ms:.3f} ms ${it.b} B').join(' / ')})')
	}
	println('SEAL-BG-186: ${sizes.last()} vs ${sizes[0]}: ${mss.last() / mss[0]:.2f}x ms, ${f64(bytes.last()) / f64(bytes[0]):.2f}x B (bar: at most 1.25x)')
	assert f64(bytes.last()) <= 1.25 * f64(bytes[0]), 'a background seal allocated ${bytes.last()} B with ${sizes.last()} erased addresses, ${bytes[0]} B with ${sizes[0]}: it grows with the erased set'
}

fn test_a_payload_erased_while_a_background_seal_runs_stays_erased_186() {
	root := s186_root('during')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := s186_open(url)
	mut addrs := ['']
	for i in 1 .. 41 {
		addrs << s186_append(j, i)
	}
	// seq 7 erased before the job starts, seq 5 between its start and its commit
	assert s186_delete(j, addrs[7]) == 'true', 'delete-doc of seq 7 before the seal'
	mut ms := s186_ms(j)
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start'
	assert s186_delete(j, addrs[5]) == 'true', 'delete-doc of seq 5 while the seal runs'
	jrun_seal_bg_join(mut ms) or { panic(err) }
	for s in 1 .. 41 {
		assert s186_hydrates(j, s) == (s != 5 && s != 7), 'seq ${s} after the join'
	}
	store_jrun_seal(mut ms) or { panic(err) }
	for s in 1 .. 41 {
		assert s186_hydrates(j, s) == (s != 5 && s != 7), 'seq ${s} after the next seal'
	}
	s186_close(j)
	j2 := s186_open(url)
	for s in 1 .. 41 {
		assert s186_hydrates(j2, s) == (s != 5 && s != 7), 'seq ${s} after the reopen'
	}
	for s in 41 .. 44 {
		s186_append(j2, s)
	}
	assert s186_hydrates(j2, 43)
	s186_close(j2)
}

// JUDGED design-store151u 02:11 (1): a delete whose erased list fails to write is taken back
// (jrun_unerase) and raises; a background seal running between its put and its take-back must
// not write the frame in the erased form. The seams order it with no sleep: the worker is held
// at its start (g_jrun_bg_hold) and the erase lets it run to its end while the address is in
// the set (g_jrun_erase_mid), then the write fails. The payload reads as appended after the
// join, after the next seal and after a reopen; a second delete still erases it.
fn test_a_taken_back_delete_while_a_background_seal_runs_loses_nothing_186() {
	root := s186_root('undo')
	g_jrun_seal_bytes = 1 << 30
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_jrun_erase_write_fail = false
		g_jrun_erase_mid = 0
		g_jrun_bg_hold = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := s186_open(url)
	mut addrs := ['']
	for i in 1 .. 41 {
		addrs << s186_append(j, i)
	}
	// the store holds an erasure when the job begins (seq 7's), so the worker screens frames
	assert s186_delete(j, addrs[7]) == 'true', 'delete-doc of seq 7 before the seal'
	mut ms := s186_ms(j)
	g_jrun_bg_hold = 1
	assert jrun_seal_bg_begin(mut ms), 'the background seal did not start'
	g_jrun_erase_mid = 1
	g_jrun_erase_write_fail = true
	d := s186_delete(j, addrs[5])
	g_jrun_erase_write_fail = false
	g_jrun_erase_mid = 0
	assert g_jrun_bg_hold == 0, 'the erase did not let the held seal run'
	assert d != 'true' && d != 'false', 'the delete whose list write failed raises: ${d}'
	jrun_seal_bg_join(mut ms) or { panic(err) }
	for s in 1 .. 41 {
		assert s186_hydrates(j, s) == (s != 7), 'seq ${s} after the join (the delete of seq 5 was taken back)'
	}
	store_jrun_seal(mut ms) or { panic(err) }
	for s in 1 .. 41 {
		assert s186_hydrates(j, s) == (s != 7), 'seq ${s} after the next seal'
	}
	s186_close(j)
	j2 := s186_open(url)
	for s in 1 .. 41 {
		assert s186_hydrates(j2, s) == (s != 7), 'seq ${s} after the reopen'
	}
	assert s186_delete(j2, addrs[5]) == 'true', 'a second delete erases it'
	assert !s186_hydrates(j2, 5)
	s186_close(j2)
}
