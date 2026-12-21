// vtest retry: 0
@[has_globals]
module store

// journal_close_quiesce_226_test.v — https://github.com/cx-home/cx-platform-store/issues/226
// S3 (DESIGN-226 addendum 1, piece P2): after the store's last `journal-close` returns, no file in
// the store directory changes. A bulk append-all leaves a background run-seal job in flight
// (held at its start by g_jrun_bg_hold), the journal closes, the hold is released, and the test
// quiesces: it waits for that job's thread to finish and for every fold worker on the root to
// leave (no sleep-only wait). The store dir's listing (name, size, mtime_ns) taken when the close
// returned must equal the one taken after the quiesce. A difference names the first file and
// the writers that were live when the close returned.
// CX_CQ226_N (default 96,000) sets the record count; the BIG rows (12 M, 48 M) set it on box-p
// and also read the close's wall time and the reopen's count.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

const cq226_page = 2000

struct Cq226Ent {
	size  i64
	mt_ns i64
}

fn cq226_root(tag string) string {
	base := os.getenv('CX_CQ226_TMP')
	d := os.join_path(if base != '' { base } else { os.temp_dir() }, 'cx_close_q226_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn cq226_out(line string) {
	eprintln(line)
	out := os.getenv('CX_CQ226_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn cq226_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn cq226_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn cq226_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

fn cq226_page_at(j cx.Node, from int, n int) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	mut sb := []string{cap: n}
	for i in from .. from + n {
		sb << '[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]'
	}
	evs := (cx.parse(sb.join(' ')) or { panic('parse') }).elements
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

// cq226_listing — every file under dir: its size and mtime in ns (macOS: stat(1)'s %Fm, the
// mtime with its nanoseconds; elsewhere os.stat's seconds)
fn cq226_listing(dir string) map[string]Cq226Ent {
	mut m := map[string]Cq226Ent{}
	$if macos {
		r := os.execute("find '${dir}' -type f -exec stat -f '%z|%Fm|%N' {} +")
		assert r.exit_code == 0, 'listing ${dir}: ${r.output}'
		for ln in r.output.split_into_lines() {
			f := ln.split_nth('|', 3)
			if f.len != 3 {
				continue
			}
			sec := f[1].all_before('.').i64()
			frac := (f[1].all_after('.') + '000000000')[..9].i64()
			m[f[2][dir.len + 1..]] = Cq226Ent{
				size:  f[0].i64()
				mt_ns: sec * 1_000_000_000 + frac
			}
		}
	} $else {
		for p in os.walk_ext(dir, '') {
			st := os.stat(p) or { continue }
			m[p[dir.len + 1..]] = Cq226Ent{
				size:  i64(st.size)
				mt_ns: i64(st.mtime) * 1_000_000_000
			}
		}
	}
	return m
}

// cq226_diff — the files that differ between two listings, sorted (gone / new / changed)
fn cq226_diff(a map[string]Cq226Ent, b map[string]Cq226Ent) []string {
	mut d := []string{}
	for k, v in a {
		if w := b[k] {
			if w != v {
				d << '${k} changed (${v.size} B -> ${w.size} B, mtime +${w.mt_ns - v.mt_ns} ns)'
			}
		} else {
			d << '${k} gone (${v.size} B)'
		}
	}
	for k, w in b {
		if k !in a {
			d << '${k} new (${w.size} B)'
		}
	}
	d.sort()
	return d
}

fn cq226_fold_active(root string) int {
	mut l := unsafe { g_fold_reg_lock }
	l.@lock()
	n := g_fold_active[root]
	l.unlock()
	return n
}

fn cq226_reset() {
	g_jrun_seal_bytes = 0
	g_jrun_seal_first = 0
	g_jrun_197_p5 = -1
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	g_jrn_run_lane = false
}

fn test_close_leaves_no_writer_in_the_store_dir_226() {
	n_want := os.getenv_opt('CX_CQ226_N') or { '96000' }.int()
	big := n_want > 1_000_000
	root := cq226_root('n${n_want}')
	defer {
		cq226_reset()
		os.rmdir_all(root) or {}
		if os.getenv('CX_CQ226_OUT') != '' {
			cq226_out('CLOSE-QUIESCE-226 rmdir_all: root exists ${os.exists(root)}')
		}
	}
	g_jrun_197_p5 = 1
	if !big {
		// a small row: a seal bound of 64 KiB starts background jobs within a few pages
		g_jrun_seal_bytes = 64 * 1024
		g_jrun_seal_first = 64 * 1024
	}
	url := 'file://${root}/s'
	dir := os.join_path(root, 's')
	j := cq226_open(url)
	ms := cq226_ms(j)
	ms_root := ms.root
	t0 := time.sys_mono_now()
	mut p := 0
	pages := (n_want + cq226_page - 1) / cq226_page
	for p < pages - 1 {
		cq226_page_at(j, 1 + p * cq226_page, cq226_page)
		p++
	}
	// the job in flight at close: the hold goes on before the last page, the job running now
	// ends (it passed its start), and the last page's flush adopts it and begins the next one on
	// the rest, which the hold keeps at its start until the close has returned
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	jrun_seal_bg_wait(ms)
	job0 := jrun_bg_get(ms)
	cq226_page_at(j, 1 + p * cq226_page, cq226_page)
	p++
	n := p * cq226_page
	t_app := time.sys_mono_now()
	mut job := jrun_bg_get(ms)
	if (job == unsafe { nil } || job == job0) && ms.obj_pack != unsafe { nil } {
		// the last page began none: begin one on the log's rest (as the next append's flush
		// would), after the finished one is adopted
		mut msm := unsafe { ms }
		store_lock_enter(mut msm)
		jrun_seal_bg_join(mut msm) or { panic(err) }
		if store_jrun_holding(ms) && jrun_bg_get(ms) == unsafe { nil }
			&& ms.obj_pack.run_live_bytes() > 0 {
			_ := jrun_seal_bg_begin(mut msm)
		}
		store_lock_exit(mut msm)
		job = jrun_bg_get(ms)
	}
	job_held := job != unsafe { nil } && stdatomic.load_u64(&job.done) == 0
	folds_before := cq226_fold_active(ms_root)
	// a close that waits for the held job would hang: a watchdog lets it go after 120 s, and the
	// test reads that as the close having waited (dog = 1)
	mut stop := unsafe { &u64(malloc(8)) }
	mut dog := unsafe { &u64(malloc(8)) }
	unsafe {
		*stop = 0
		*dog = 0
	}
	wd := spawn fn (stop &u64, dog &u64) {
		t0 := time.sys_mono_now()
		for stdatomic.load_u64(stop) == 0 {
			if time.sys_mono_now() - t0 > u64(120) * 1_000_000_000 {
				stdatomic.store_u64(dog, 1)
				stdatomic.store_u64(&g_jrun_bg_hold, 0)
				return
			}
			time.sleep(5 * time.millisecond)
		}
	}(stop, dog)
	tc0 := time.sys_mono_now()
	cq226_close(j)
	tc1 := time.sys_mono_now()
	stdatomic.store_u64(stop, 1)
	wd.wait()
	waited := stdatomic.load_u64(dog)
	at_close := cq226_listing(dir)
	folds_at := cq226_fold_active(ms_root)
	job_done_at := job != unsafe { nil } && stdatomic.load_u64(&job.done) != 0
	seal_live := ms.seal_job != unsafe { nil }
	// quiesce: the job's thread ends, and every fold worker on the root leaves (bounded: 120 s)
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	q0 := time.sys_mono_now()
	for job != unsafe { nil } && stdatomic.load_u64(&job.done) == 0
		&& time.sys_mono_now() - q0 < u64(120) * 1_000_000_000 {
		time.sleep(time.millisecond)
	}
	for cq226_fold_active(ms_root) > 0 && time.sys_mono_now() - q0 < u64(120) * 1_000_000_000 {
		time.sleep(time.millisecond)
	}
	job_done := job == unsafe { nil } || stdatomic.load_u64(&job.done) != 0
	folds_after := cq226_fold_active(ms_root)
	after := cq226_listing(dir)
	diff := cq226_diff(at_close, after)
	app_ms := f64(t_app - t0) / 1e6
	close_ms := f64(tc1 - tc0) / 1e6
	first := if diff.len > 0 { diff[0] } else { 'none' }
	cq226_out('CLOSE-QUIESCE-226 ${n} records: append-all ${app_ms:.0f} ms; close ${close_ms:.1f} ms; job held at close ${job_held}, done at close return ${job_done_at}, done after quiesce ${job_done}; fold workers before close ${folds_before}, at close return ${folds_at}, after quiesce ${folds_after}; seal job live ${seal_live}; watchdog ${waited}; listing ${at_close.len} files at close, ${after.len} after quiesce, ${diff.len} differ; first: ${first}')
	for d in diff {
		cq226_out('CLOSE-QUIESCE-226 differs: ${d}')
	}
	assert job_done && folds_after == 0, 'the quiesce did not finish (job done ${job_done}, fold workers ${folds_after})'
	assert diff.len == 0, 'after journal-close returned, ${diff.len} file(s) in the store dir changed; first: ${first} (job held ${job_held}, fold workers at close return ${folds_at}, seal job live ${seal_live})'
	if big || os.getenv('CX_CQ226_OUT') != '' {
		j2 := cq226_open(url)
		jj, _, _ := jrn_get_open(j2)
		first_seq, last := jrn_run_span(jj.store_id, jj.tenant, '')
		cq226_close(j2)
		cq226_out('CLOSE-QUIESCE-226 reopen: span ${first_seq}..${last} (want 1..${n})')
		assert first_seq == 1 && last == n, 'reopen span ${first_seq}..${last}, want 1..${n}'
	}
}

// the fold worker (#225 S2, #779): a background fold outlives the store's final close by design
// ("close never joins it"). Held at the entry of its commit (cxstore.fold_commit_pause_arm: its
// merge is written), the store takes its final close, the hold is let go and the root quiesced
// (store_fold_quiesce_root). The listing at the close's return must equal the one after.
fn cq226_call(name string, args []cx.Node) cx.Node {
	r := store_stdlib_builtin(name, args) or { panic('${name} returned none') }
	assert !is_err_value(r), '${name}: ${render_canonical(r)}'
	return r
}

fn test_close_leaves_no_fold_writer_in_the_store_dir_226() {
	$if !(linux || macos) {
		return
	}
	caps_set_all()
	root := cq226_root('fold')
	dir := os.join_path(root, 's')
	defer {
		cxstore.fold_commit_pause_release()
		os.rmdir_all(root) or {}
	}
	h := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := durability_apply(h, 'none') {
		panic('durability: ${render_canonical(e)}')
	}
	mut ms := store_for_guard(h) or { panic('no store behind the handle') }
	ms_root := ms.root
	ms.obj_pack.set_active_seal(40)
	paused0, resumed0 := cxstore.fold_commit_pause_counts()
	cxstore.fold_commit_pause_arm()
	mut docs := []string{}
	for docs.len < 20000 {
		p, _ := cxstore.fold_commit_pause_counts()
		if p != paused0 {
			break
		}
		r := cq226_call('store-put-doc-text', [h, store_str('[doc n=${docs.len} tag=cq226]')])
		docs << sw_scalar(r)
	}
	p1, _ := cxstore.fold_commit_pause_counts()
	assert p1 == paused0 + 1, 'no fold worker reached its commit in ${docs.len} puts'
	// the hold is let go 200 ms after the close begins, from another thread: a close that joins
	// the worker returns after it, one that lets it go returns at once and the commit lands later
	mut stop := unsafe { &u64(malloc(8)) }
	mut dog := unsafe { &u64(malloc(8)) }
	unsafe {
		*stop = 0
		*dog = 0
	}
	wd := spawn fn (stop &u64, dog &u64) {
		t0 := time.sys_mono_now()
		for stdatomic.load_u64(stop) == 0 {
			if time.sys_mono_now() - t0 > u64(200) * 1_000_000 {
				stdatomic.store_u64(dog, 1)
				cxstore.fold_commit_pause_release()
				return
			}
			time.sleep(time.millisecond)
		}
	}(stop, dog)
	folds_before := cq226_fold_active(ms_root)
	tc0 := time.sys_mono_now()
	cq226_call('store-close', [h])
	tc1 := time.sys_mono_now()
	at_close := cq226_listing(dir)
	folds_at := cq226_fold_active(ms_root)
	_, resumed_at := cxstore.fold_commit_pause_counts()
	stdatomic.store_u64(stop, 1)
	wd.wait()
	cxstore.fold_commit_pause_release()
	store_fold_quiesce_root(ms_root)
	_, resumed := cxstore.fold_commit_pause_counts()
	after := cq226_listing(dir)
	diff := cq226_diff(at_close, after)
	first := if diff.len > 0 { diff[0] } else { 'none' }
	close_ms := f64(tc1 - tc0) / 1e6
	cq226_out('CLOSE-QUIESCE-226 fold: ${docs.len} puts; close ${close_ms:.1f} ms; fold workers before close ${folds_before}, at close return ${folds_at}; held commit resumed ${resumed_at - resumed0} at close return, ${resumed - resumed0} after quiesce; released by the timer ${stdatomic.load_u64(dog)}; listing ${at_close.len} files at close, ${after.len} after quiesce, ${diff.len} differ; first: ${first}')
	for d in diff {
		cq226_out('CLOSE-QUIESCE-226 fold differs: ${d}')
	}
	assert diff.len == 0, 'after store-close returned, ${diff.len} file(s) in the store dir changed; first: ${first} (fold workers at close return ${folds_at}, the held commit resumed ${resumed_at - resumed0} at the close\'s return)'
	assert folds_at == 0 && resumed_at == resumed0 + 1, 'the close returned with a fold worker live (${folds_at}) or its commit not run (${resumed_at - resumed0})'
	// nothing lost: every document reads after a reopen
	h2 := store_open_impl('file://${dir}', '', '', false, true, map[string]string{})
	assert !is_err_value(h2), 'reopen: ${render_canonical(h2)}'
	for i, d in docs {
		g := cq226_call('store-get-doc', [h2, store_str(d)])
		assert g.is_element(), 'doc ${i} lost'
	}
	cq226_call('store-close', [h2])
	store_fold_quiesce_root(ms_root)
}
