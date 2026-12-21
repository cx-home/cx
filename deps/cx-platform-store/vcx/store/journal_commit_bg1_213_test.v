// vtest retry: 0
module store

// https://github.com/cx-home/cx-platform-store/issues/213 piece B (DESIGN-213): a `background`
// commit of one laned journal record writes its record and answers; the group commit's ticket and
// lead, the pack flush's polls and the run seal's staging are the store flusher's next pass
// (store_bg1_commit, store_bg_settle).
//   (1) 3,000 appends one at a time at `background`, the run seal bound small so it comes due
//       many times: the group commit makes no flush for them (red: one a commit), background
//       seals are still adopted, a copy of the store's directory taken right after the last
//       answer (what a killed process leaves) reopens with every append, and so does the
//       store after its close;
//   (2) CX_STORE_213_B=0 (g_213b_mode 2): every commit through the group commit, as before;
//   (3) a failed write (cxstore.fail_next_log_write, the append a leader and the piece both make):
//       what the caller is told, what the next append answers and what a reopen holds are the
//       same with the switch on and off;
//   (4) a failed settle (g_213b_fail_settle): counted, and until a settle succeeds the next
//       commit goes through the group commit (whose leader answers its caller); after one, the
//       piece again, and a reopen holds every append;
//   (5) a log brought to its rotation bound (8 MiB of 4 KB records): the commit whose write
//       brings it due goes through the group commit (g_213b_due_gc; its leader makes the
//       rotation's flush, not the append's hold), the log rotates once, and the commits after
//       the rotation take the piece again (design-store216d 09:40 ET 12-17);
//   (6) a finished background seal whose install brings the log due (its blobs past the bound):
//       that commit goes through the group commit (g_213b_job_gc), whose leader seals the rest
//       and rotates the log — not the append's hold (box-p c2.log: 19.8-24.8 ms there).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

fn jb1_open(url string) cx.Node {
	return jb1_open_fi(url, '2')
}

fn jb1_open_fi(url string, fi string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('tenant-17'),
		cx.mk_map([cx.mk_entry('durability', cx.mk_string('background')),
			cx.mk_entry('flush-interval-ms', cx.mk_string(fi))])]) or { panic('open ${url}') }
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jb1_append(j cx.Node, i int) {
	ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:sync${i % 3}')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn jb1_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

fn jb1_verify(url string) string {
	j := jb1_open(url)
	r := journal_stdlib_builtin('journal-verify', [j, cx.mk_map([])]) or { panic('verify') }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	return render_canonical(r)
}

// jb1_row — n appends one at a time; answers the group commit's flushes over them and the
// background seals adopted
fn jb1_row(root string, n int) (u64, u64) {
	url := 'file://${root}/s'
	j := jb1_open(url)
	ms := jb1_ms(j)
	f0 := store_group_commit_flushes(ms)
	bg0 := g_jrun_bg_seals
	for i in 1 .. n + 1 {
		jb1_append(j, i)
		if i % 500 == 0 {
			time.sleep(5 * time.millisecond) // a flusher pass or two
		}
	}
	flushes := store_group_commit_flushes(ms) - f0
	// what a killed process leaves: the directory as the last answer left it
	kill := '${root}/kill'
	os.cp_all('${root}/s', kill, true) or { panic(err) }
	bg := g_jrun_bg_seals - bg0
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	vk := jb1_verify('file://${kill}')
	assert vk.contains('valid=true') && vk.contains('checked-to=${n}'), 'the killed copy: ${vk}'
	vc := jb1_verify(url)
	assert vc.contains('valid=true') && vc.contains('checked-to=${n}'), 'after the close: ${vc}'
	return flushes, bg
}

fn test_a_background_commit_of_one_record_makes_no_group_commit_flush_213() {
	root := os.join_path(os.temp_dir(), 'cx_jb1213_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 64 * 1024
	g_213b_mode = 1
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_213b_mode = 0
		os.rmdir_all(root) or {}
	}
	n := 3000
	d0 := g_213b_due_gc + g_213b_job_gc
	flushes, bg := jb1_row(root, n)
	due := g_213b_due_gc + g_213b_job_gc - d0
	eprintln('BG1-213 on: ${n} appends at background, group-commit flushes ${flushes} (sent there by the guard ${due}: a log due to rotate, a finished seal to install), background seals adopted ${bg}')
	assert flushes == due, '${flushes} group-commit flushes for ${n} background commits of one record, ${due} of them sent there by the guard'
	assert due < u64(n / 2), '${due} of ${n} commits found the log due to rotate'
	assert bg >= 1, 'no background seal was adopted: the flusher made no settle'
}

fn test_the_switch_off_commits_through_the_group_commit_213() {
	root := os.join_path(os.temp_dir(), 'cx_jb1213o_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 64 * 1024
	g_213b_mode = 2
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_213b_mode = 0
		os.rmdir_all(root) or {}
	}
	n := 600
	flushes, bg := jb1_row(root, n)
	eprintln('BG1-213 off: ${n} appends at background, group-commit flushes ${flushes}, background seals adopted ${bg}')
	assert flushes >= u64(n), '${flushes} group-commit flushes for ${n} commits with the switch off'
}

fn jb1_try(j cx.Node, i int) string {
	ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${i}]]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:sync')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return 'raised: ${err.msg()}' }
	return if is_err_value(r) { 'err ${render_canonical(r)}' } else { 'ok' }
}

// jb1_failed — five appends, the sixth with the next log write failing, a seventh; the close;
// answers what the sixth's caller was told, the seventh's answer and what a reopen holds (the
// store's root read as <root>)
fn jb1_failed(root string, mode int) (string, string, string) {
	g_213b_mode = mode
	url := 'file://${root}/s'
	j := jb1_open(url)
	for i in 1 .. 6 {
		jb1_append(j, i)
	}
	time.sleep(10 * time.millisecond) // a flusher pass: nothing owed, nothing staged
	cxstore.fail_next_log_write()
	r6 := jb1_try(j, 6)
	r7 := jb1_try(j, 7)
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	v := jb1_verify(url)
	return r6.replace(root, '<root>'), r7.replace(root, '<root>'), v.replace(root, '<root>')
}

fn test_a_failed_write_reads_the_same_with_the_switch_on_and_off_213() {
	base := os.join_path(os.temp_dir(), 'cx_jb1213f_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		g_jrn_run_lane = false
		g_213b_mode = 0
		os.rmdir_all(base) or {}
	}
	on6, on7, onv := jb1_failed('${base}/on', 1)
	off6, off7, offv := jb1_failed('${base}/off', 2)
	eprintln('BG1-213 failed write on:  sixth ${on6} | seventh ${on7} | reopen ${onv}')
	eprintln('BG1-213 failed write off: sixth ${off6} | seventh ${off7} | reopen ${offv}')
	assert on6 != 'ok', 'the failed write answered ok with the switch on'
	assert on6 == off6, 'the failed write\'s caller is told: on ${on6}, off ${off6}'
	assert on7 == off7, 'the next append: on ${on7}, off ${off7}'
	assert onv == offv, 'a reopen holds: on ${onv}, off ${offv}'
}

fn test_a_failed_settle_sends_commits_through_the_group_commit_until_one_succeeds_213() {
	root := os.join_path(os.temp_dir(), 'cx_jb1213s_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_213b_mode = 1
	defer {
		g_jrn_run_lane = false
		g_213b_mode = 0
		g_213b_fail_settle = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jb1_open(url)
	mut ms := jb1_ms(j)
	for i in 1 .. 11 {
		jb1_append(j, i)
	}
	time.sleep(10 * time.millisecond)
	s0 := g_213b_settle_fails
	g_213b_fail_settle = 1 << 30 // every settle fails until it is let go
	jb1_append(j, 11) // the piece's commit: one settle owed
	mut waited := 0
	for g_213b_settle_fails == s0 && waited < 2000 {
		time.sleep(time.millisecond)
		waited++
	}
	assert g_213b_settle_fails > s0, 'no settle failed in 2 s (the flusher made no pass)'
	f0 := store_group_commit_flushes(ms)
	r12 := jb1_try(j, 12)
	f1 := store_group_commit_flushes(ms)
	assert r12 == 'ok', 'the commit after a failed settle: ${r12}'
	assert f1 == f0 + 1, 'the commit after a failed settle made ${f1 - f0} group-commit flushes (want 1: its leader answers it)'
	g_213b_fail_settle = 0
	waited = 0
	for ms.bg1_err != '' && waited < 2000 {
		time.sleep(time.millisecond)
		waited++
	}
	assert ms.bg1_err == '', 'no settle succeeded in 2 s after the fault went: ${ms.bg1_err}'
	jb1_append(j, 13)
	f2 := store_group_commit_flushes(ms)
	eprintln('BG1-213 failed settle: failures ${g_213b_settle_fails - s0}, the next commit ${f1 - f0} group-commit flush, after a good settle ${f2 - f1}')
	assert f2 == f1, 'after a settle succeeded the commit still went through the group commit'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	v := jb1_verify(url)
	assert v.contains('valid=true') && v.contains('checked-to=13'), 'reopen: ${v}'
}

fn jb1_big(j cx.Node, i int, pad string) {
	ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [note "${pad}"]]]') or {
		panic('parse')
	}).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('service:sync')),
		cx.mk_entry('authority', cx.mk_string('binding:t'))])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn test_the_commit_that_brings_the_log_due_to_rotate_goes_through_the_group_commit_213() {
	root := os.join_path(os.temp_dir(), 'cx_jb1213r_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 1 << 40 // no run seal by its bytes bound: the log's own bound decides
	g_213b_mode = 1
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_213b_mode = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	j := jb1_open(url)
	ms := jb1_ms(j)
	pad := 'x'.repeat(4000)
	gen0, _ := ms.obj_pack.active_refs_gen_n()
	f0 := store_group_commit_flushes(ms)
	d0 := g_213b_due_gc
	mut gen := gen0
	mut rotations := 0
	mut first_due := 0 // the append at which the guard first sent a commit to the group commit
	mut rotated_at := 0
	mut f_pre := u64(0) // group-commit flushes before that append
	mut f_rot := u64(0) // group-commit flushes through the append that rotated the log
	mut i := 0
	// 8 MiB of 4 KB records is ~2,050; stop 200 appends past the rotation
	for i < 4000 && (rotated_at == 0 || i < rotated_at + 200) {
		i++
		fb := store_group_commit_flushes(ms) - f0
		jb1_big(j, i, pad)
		if first_due == 0 && g_213b_due_gc > d0 {
			first_due = i
			f_pre = fb
		}
		g, _ := ms.obj_pack.active_refs_gen_n()
		if g != gen {
			gen = g
			rotations++
			if rotated_at == 0 {
				rotated_at = i
				f_rot = store_group_commit_flushes(ms) - f0
			}
		}
		if i % 100 == 0 {
			time.sleep(3 * time.millisecond) // a flusher pass
		}
	}
	due := g_213b_due_gc - d0
	flushes := store_group_commit_flushes(ms) - f0
	// past the rotation: the piece again
	time.sleep(20 * time.millisecond)
	d1 := g_213b_due_gc
	f1 := store_group_commit_flushes(ms)
	for k in 1 .. 51 {
		jb1_big(j, i + k, pad)
	}
	after_due := g_213b_due_gc - d1
	after_flushes := store_group_commit_flushes(ms) - f1
	eprintln('BG1-213 rotation: ${i} appends of 4 KB, first due at ${first_due}, rotated at ${rotated_at} (${rotations} rotation), commits sent there by the guard ${due}, group-commit flushes ${flushes} (before the first due ${f_pre}, from it through the rotation ${f_rot - f_pre}, after ${flushes - f_rot}); 50 after it: due ${after_due}, flushes ${after_flushes}')
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	assert first_due > 0, 'no commit found the log due to rotate in ${i} appends of 4 KB'
	assert rotations == 1, '${rotations} rotations of the log'
	assert first_due <= rotated_at, 'the log rotated at ${rotated_at} before any commit was sent to the group commit (${first_due})'
	// the piece takes every commit until the log comes due; from the commit that brings it due
	// to the rotation the commits go through the group commit (the guard, or the seal it
	// started in flight), as with the switch off; after the rotation, the piece again
	assert f_pre == 0, '${f_pre} group-commit flushes before the log came due'
	assert f_rot - f_pre >= due && f_rot - f_pre <= u64(rotated_at - first_due + 1), '${f_rot - f_pre} group-commit flushes from append ${first_due} through ${rotated_at}'
	assert flushes == f_rot, '${flushes - f_rot} group-commit flushes after the rotation'
	assert after_due == 0 && after_flushes == 0, 'after the rotation: ${after_due} commits sent to the group commit, ${after_flushes} flushes'
	v := jb1_verify(url)
	n := i + 50
	assert v.contains('valid=true') && v.contains('checked-to=${n}'), 'reopen: ${v}'
}

fn test_a_finished_seal_whose_install_brings_the_log_due_goes_through_the_group_commit_213() {
	root := os.join_path(os.temp_dir(), 'cx_jb1213i_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 64 * 1024
	g_213b_mode = 1
	// cx-platform-store#197 P5 pinned off: this case reads the commit's install of a finished
	// seal; with P5 on, the op's end adopts that seal first (store_jrun_op_adopt), so no commit
	// is left to send it to the group commit
	g_jrun_197_p5 = 0
	// the seal-now commits B makes, counted (CX_COLD_STATS's switch)
	w0 := g_wl_stat
	g_wl_stat = true
	defer {
		g_jrun_197_p5 = -1
		g_wl_stat = w0
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		g_213b_mode = 0
		os.rmdir_all(root) or {}
	}
	url := 'file://${root}/s'
	// a flusher pass a second: a finished seal is installed by the next commit (its seal-now
	// branch), as in a 200,000-emit run at 10 ms, not by the flusher's settle
	j := jb1_open_fi(url, '1000')
	mut ms := jb1_ms(j)
	bg0 := g_jrun_bg_seals
	mut i := 0
	for i < 3000 && g_jrun_bg_seals == bg0 {
		i++
		jb1_append(j, i)
		if i % 100 == 0 {
			time.sleep(3 * time.millisecond)
		}
	}
	assert g_jrun_bg_seals > bg0, 'no background seal adopted in ${i} appends'
	// the log's bound is one object away: the next finished seal's install brings it due, and
	// the flush that installs it seals the rest and rotates the log (store_jrun_seal_flushed)
	ms.obj_pack.set_active_seal(ms.obj_pack.active_count() + 1)
	gen0, _ := ms.obj_pack.active_refs_gen_n()
	j0 := g_213b_job_gc
	r0 := g_213b_sn_rot1 + g_213b_sn_rot0
	mut rot_at := 0
	mut rot_flushes := u64(0) // the group commit's flushes the rotating append made
	for i < 6000 && rot_at == 0 {
		i++
		f := store_group_commit_flushes(ms)
		jb1_append(j, i)
		g, _ := ms.obj_pack.active_refs_gen_n()
		if g != gen0 {
			rot_at = i
			rot_flushes = store_group_commit_flushes(ms) - f
		}
		if i % 100 == 0 {
			time.sleep(3 * time.millisecond)
		}
	}
	sent := g_213b_job_gc - j0
	inline := g_213b_sn_rot1 + g_213b_sn_rot0 - r0
	ms.obj_pack.set_active_seal(if ms.pack_seal > 0 { ms.pack_seal } else { cxstore.pack_active_seal_objects })
	// past it, once a flusher pass made the group commit's batch durable: the piece again
	time.sleep(1100 * time.millisecond)
	f1 := store_group_commit_flushes(ms)
	for k in 1 .. 21 {
		jb1_append(j, i + k)
	}
	after := store_group_commit_flushes(ms) - f1
	eprintln('BG1-213 install: rotated at append ${rot_at} (its group-commit flushes ${rot_flushes}), installs sent to the group commit ${sent}, rotations in B\'s hold ${inline}; 20 after it: flushes ${after}')
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	assert rot_at > 0, 'the log did not rotate in ${i} appends'
	assert sent >= 1, 'no finished seal\'s install was sent to the group commit'
	assert inline == 0, '${inline} rotations in B\'s hold: a finished seal\'s install and the rotation after it in the append\'s hold'
	assert rot_flushes >= 1, 'the append at which the log rotated was B\'s own commit'
	assert after == 0, '${after} group-commit flushes after the rotation'
	v := jb1_verify(url)
	assert v.contains('valid=true') && v.contains('checked-to=${i + 20}'), 'reopen: ${v}'
}

// https://github.com/cx-home/cx-platform-store/issues/222: (7) a background seal still in flight
// at the last commit (it left the run seal's steps to the flusher, bg1_owed), whose install brings
// the log due, with no later commit and a 1 s flush interval: the flusher's settle does not make
// that install and the rotation after it under the op-lock (box-p ds213a parts stats.err:
// `flusher settles … rotated=1 max-us=20567`). It leaves them owed (g_213b_fs_left); the next
// commit goes through the group commit (g_213b_job_gc), whose leader installs it; that install
// brings the log due, and a later group commit's flush rotates it, as with the switch off (box-2
// read 02:05 ET 12-19). Or the close's joins take the job. A reopen holds every append either way.
fn jb1_222_late(root string, url string) (cx.Node, &MemStore, int, u64) {
	j := jb1_open_fi(url, '1000')
	mut ms := jb1_ms(j)
	bg0 := g_jrun_bg_seals
	mut i := 0
	for i < 3000 && g_jrun_bg_seals == bg0 {
		i++
		jb1_append(j, i)
		if i % 100 == 0 {
			time.sleep(3 * time.millisecond)
		}
	}
	assert g_jrun_bg_seals > bg0, 'no background seal adopted in ${i} appends'
	// append until the last commit leaves a seal in flight to the flusher
	for i < 40000 {
		i++
		jb1_append(j, i)
		job := jrun_bg_get(ms)
		if ms.bg1_owed && job != unsafe { nil } && stdatomic.load_u64(&job.done) == 0 {
			break
		}
	}
	job := jrun_bg_get(ms)
	assert ms.bg1_owed && job != unsafe { nil }, 'no commit left a seal in flight in ${i} appends'
	// the seal finishes before the flusher's passes look (no commit installs it: none is made).
	// Read alone on a quiet box, a pass could come while it ran, or while a refs checkpoint job
	// was in flight (store_213b_install_rotates reads no rotating install then): that pass settled
	// with nothing to rotate and cleared the owed steps, and the next pass read left=0
	// (store-write74 09:44, 3 of 3 red alone)
	for k := 0; k < 4000 && stdatomic.load_u64(&job.done) == 0; k++ {
		time.sleep(500 * time.microsecond)
	}
	assert stdatomic.load_u64(&job.done) != 0, 'the seal in flight did not finish in 2 s'
	// the log's bound one object away: that seal's install brings it due
	store_lock_enter(mut ms)
	assert jrun_bg_get(ms) == job, 'the seal in flight was installed with no commit'
	store_ckpt_join(mut ms)
	ms.bg1_owed = true
	ms.obj_pack.set_active_seal(ms.obj_pack.active_count() + 1)
	gen0, _ := ms.obj_pack.active_refs_gen_n()
	store_lock_exit(mut ms)
	// two flusher passes, no commit
	time.sleep(2300 * time.millisecond)
	return j, ms, i, gen0
}

fn jb1_222_setup(name string, p5 i8) (string, string, bool) {
	root := os.join_path(os.temp_dir(), 'cx_jb1222${name}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	g_jrun_seal_bytes = 64 * 1024
	g_213b_mode = 1
	// cx-platform-store#197 P5: off for the arms that read the commit's install (with it on, an op's
	// end adopts the finished seal first, as test (6) says); the P5 arm reads it on
	g_jrun_197_p5 = p5
	w0 := g_wl_stat
	g_wl_stat = true
	return root, 'file://${root}/s', w0
}

fn jb1_222_done(root string, w0 bool) {
	g_wl_stat = w0
	g_jrun_197_p5 = -1
	g_jrun_seal_bytes = 0
	g_jrn_run_lane = false
	g_213b_mode = 0
	os.rmdir_all(root) or {}
}

fn test_the_flushers_settle_leaves_a_rotating_install_to_the_next_commit_222() {
	root, url, w0 := jb1_222_setup('n', 0)
	defer {
		jb1_222_done(root, w0)
	}
	r0 := g_213b_fs_rot
	l0 := g_213b_fs_left
	j, mut ms, i, gen0 := jb1_222_late(root, url)
	rot := g_213b_fs_rot - r0
	left := g_213b_fs_left - l0
	g1, _ := ms.obj_pack.active_refs_gen_n()
	eprintln('BG1-222 next: seal in flight at append ${i}; after two passes: settles rotated=${rot} left=${left} log rotated ${g1 != gen0}')
	assert rot == 0, 'the flusher\'s settle rotated the log ${rot} time(s) (rotated=${rot}): a finished seal\'s install and the rotation after it under the op-lock on the flusher\'s thread'
	assert g1 == gen0, 'the log rotated with no commit'
	assert left >= 1, 'no settle left the rotating install owed'
	// the next commit: through the group commit, whose leader installs the finished seal
	jg0 := g_213b_job_gc
	f0 := store_group_commit_flushes(ms)
	jb1_append(j, i + 1)
	jg := g_213b_job_gc - jg0
	fl := store_group_commit_flushes(ms) - f0
	inst := jrun_bg_get(ms) == unsafe { nil }
	eprintln('BG1-222 next: the next append sent to the group commit ${jg}, its flushes ${fl}, the seal installed ${inst}')
	assert jg == 1, 'the next commit was not sent to the group commit for the install (${jg})'
	assert fl >= 1 && inst, 'the group commit did not install the finished seal (flushes ${fl})'
	// the log is due now: the commits after it go through the group commit (the guard), as with
	// the switch off, and one of their flushes rotates it — never a settle or B's seal-now
	sn0 := g_213b_sn_rot0 + g_213b_sn_rot1
	mut n := i + 1
	mut g2 := gen0
	for n < i + 3000 && g2 == gen0 {
		n++
		jb1_append(j, n)
		g2, _ = ms.obj_pack.active_refs_gen_n()
		if n % 100 == 0 {
			time.sleep(3 * time.millisecond)
		}
	}
	rot2 := g_213b_fs_rot - r0
	sn := g_213b_sn_rot0 + g_213b_sn_rot1 - sn0
	eprintln('BG1-222 next: rotated at append ${n} (${n - i} after the seal in flight), settles rotated=${rot2}, seal-now rotations ${sn}, settles left ${g_213b_fs_left - l0}')
	assert g2 != gen0, 'the log did not rotate in ${n - i} appends after it came due'
	assert rot2 == 0 && sn == 0, 'the rotation was made by a settle (${rot2}) or in B\'s hold (${sn})'
	ms.obj_pack.set_active_seal(if ms.pack_seal > 0 { ms.pack_seal } else { cxstore.pack_active_seal_objects })
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	v := jb1_verify(url)
	assert v.contains('valid=true') && v.contains('checked-to=${n}'), 'reopen: ${v}'
}

fn test_the_flushers_settle_leaves_a_rotating_install_to_the_close_222() {
	root, url, w0 := jb1_222_setup('c', 0)
	defer {
		jb1_222_done(root, w0)
	}
	r0 := g_213b_fs_rot
	j, ms, i, gen0 := jb1_222_late(root, url)
	rot := g_213b_fs_rot - r0
	g1, _ := ms.obj_pack.active_refs_gen_n()
	eprintln('BG1-222 close: seal in flight at append ${i}; after two passes: settles rotated=${rot} log rotated ${g1 != gen0}')
	assert rot == 0, 'the flusher\'s settle rotated the log ${rot} time(s) (rotated=${rot})'
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	v := jb1_verify(url)
	assert v.contains('valid=true') && v.contains('checked-to=${i}'), 'reopen after the close: ${v}'
}

// (7) with #197 P5 on (the store's default): an op's end adopts a finished seal (store_jrun_op_adopt,
// a flush of the seal's blobs and its install, no rotation), the flusher's own passes too. The
// flusher's settle still makes no rotating flush, whichever thread adopts the seal; appends past it
// rotate the log in a commit, and a reopen holds every append
fn test_the_flushers_settle_makes_no_rotating_flush_with_p5_on_222() {
	root, url, w0 := jb1_222_setup('p', 1)
	defer {
		jb1_222_done(root, w0)
	}
	r0 := g_213b_fs_rot
	a0 := g_jrun_op_adopts
	j, mut ms, i, gen0 := jb1_222_late(root, url)
	rot := g_213b_fs_rot - r0
	g1, _ := ms.obj_pack.active_refs_gen_n()
	eprintln('BG1-222 p5: seal in flight at append ${i}; after two passes: settles rotated=${rot} log rotated ${g1 != gen0} op adopts ${g_jrun_op_adopts - a0} job left ${jrun_bg_get(ms) != unsafe { nil }}')
	assert rot == 0, 'the flusher\'s settle rotated the log ${rot} time(s) (rotated=${rot}) with P5 on'
	mut n := i
	mut g2 := g1
	for n < i + 3000 && g2 == gen0 {
		n++
		jb1_append(j, n)
		g2, _ = ms.obj_pack.active_refs_gen_n()
		if n % 100 == 0 {
			time.sleep(3 * time.millisecond)
		}
	}
	time.sleep(1100 * time.millisecond)
	rot2 := g_213b_fs_rot - r0
	eprintln('BG1-222 p5: appended to ${n}, log rotated ${g2 != gen0}, settles rotated=${rot2}')
	assert rot2 == 0, 'a settle rotated the log (rotated=${rot2}) with P5 on'
	ms.obj_pack.set_active_seal(if ms.pack_seal > 0 { ms.pack_seal } else { cxstore.pack_active_seal_objects })
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	v := jb1_verify(url)
	assert v.contains('valid=true') && v.contains('checked-to=${n}'), 'reopen: ${v}'
}
