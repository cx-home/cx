// vtest retry: 0
@[has_globals]
module store

// journal_run_seal_late_212_test.v — cx-platform-store#212 P1: a store's first run seal comes due
// at the log's rotation size, not at the seal bound; from then on at every seal bound.
//   (1) a short run seals nothing (with the form before, g_jrun_seal_first at the bound, the
//       same run seals: the control), and reads back after a reopen;
//   (2) a log that came due late with many seals' worth drains by background jobs of one seal
//       bound each, then rotates; the appending thread seals at most what one job left; every
//       entry reads back, before and after a reopen;
//   (3) a reopened store whose stream is sealed already seals at the bound again;
//   (4) many small runs are due at the bound (jrun_seal_first_runs), and the log's run bytes
//       the backend keeps are its records' at every step.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

const jsl_page = 200

fn jsl_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_late212_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jsl_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jsl_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jsl_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

fn jsl_page_at(j cx.Node, from int, n int) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	mut evs := []cx.Node{cap: n}
	for i in from .. from + n {
		evs << (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]') or {
			panic('parse')
		}).elements[0]
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

// jsl_all — every entry and payload 1..n as the directory answers them
fn jsl_all(j cx.Node, n int) []string {
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	assert first == 1 && last == n, 'span ${first}..${last}, want 1..${n}'
	mut out := []string{cap: n}
	for seq in 1 .. n + 1 {
		e := jrn_run_entry_at(jj.store_id, jj.tenant, '', seq) or { panic('entry ${seq}') }
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or { panic('payload ${seq}') }
		out << render_canonical(e) + '|' + p
	}
	return out
}

fn jsl_bytes_kept(ms &MemStore, what string) {
	mut n := i64(0)
	mut rr := ms.obj_pack.run_records_detached(ms.obj_pack.run_log_base())
	for i in 0 .. rr.count() {
		n += rr.read_len(i)
	}
	rr.close()
	assert ms.obj_pack.run_log_bytes() == n, '${what}: run_log_bytes ${ms.obj_pack.run_log_bytes()}, the records hold ${n}'
}

fn jsl_reset() {
	g_jrun_seal_bytes = 0
	g_jrun_seal_first = 0
	g_jrun_197_p5 = -1
	g_jrn_run_lane = false
}

fn test_a_short_run_seals_nothing_212() {
	root := jsl_root('short')
	defer {
		jsl_reset()
		os.rmdir_all(root) or {}
	}
	n := 40 * jsl_page
	mut want := []string{}
	for late in [false, true] {
		g_jrun_seal_bytes = 32 * 1024
		g_jrun_seal_first = if late { i64(64) * 1024 * 1024 } else { i64(32) * 1024 }
		url := 'file://${root}/s${late}'
		j := jsl_open(url)
		bg := g_jrun_bg_seals
		for p in 0 .. 40 {
			jsl_page_at(j, 1 + p * jsl_page, jsl_page)
		}
		ms := jsl_ms(j)
		seals := g_jrun_bg_seals - bg
		job := jrun_bg_get(ms) != unsafe { nil }
		runs := ms.obj_pack.run_count() // (the last append may be deferred)
		jsl_bytes_kept(ms, 'short, late ${late}')
		eprintln('SEAL-LATE-212 short: ${n} records, ${ms.obj_pack.run_log_bytes()} B of runs, late ${late}: ${seals} background seals, job ${job}, ${runs} runs unsealed')
		if late {
			assert seals == 0 && !job, 'a run under the first bound started a seal'
			assert runs == 40
		} else {
			assert seals > 0, 'the control sealed nothing: the case shows nothing'
		}
		jsl_close(j)
		j2 := jsl_open(url)
		got := jsl_all(j2, n)
		jsl_close(j2)
		if late {
			assert got.len == want.len
			for i, w in want {
				// (the two stores' clocks differ: the payloads are compared)
				assert got[i].all_after_last('|') == w.all_after_last('|'), 'record ${i + 1}'
			}
		} else {
			want = got.clone()
		}
	}
}

fn test_a_late_log_drains_a_bound_at_a_time_and_rotates_212() {
	root := jsl_root('drain')
	defer {
		jsl_reset()
		os.rmdir_all(root) or {}
	}
	bound := i64(32) * 1024
	g_jrun_seal_bytes = bound
	g_jrun_seal_first = 16 * bound
	// cx-platform-store#197 P5 keeps the rest of a log due to rotate in the background (the log
	// rotates at a flush that finds every run sealed, journal_run_seal_steady_197_test.v): this
	// case reads #212 P1's form, where the appending thread seals what one job left
	g_jrun_197_p5 = 0
	url := 'file://${root}/s'
	j := jsl_open(url)
	mut ms := jsl_ms(j)
	log := os.join_path(root, 's', '.cxpack-active')
	bg0, fg0 := g_jrun_bg_seals, g_jrun_seals
	mut p := 0
	for jrun_bg_get(ms) == unsafe { nil } {
		assert p < 400, 'no seal came due'
		jsl_page_at(j, 1 + p * jsl_page, jsl_page)
		p++
	}
	held := ms.obj_pack.run_log_bytes()
	assert held >= 16 * bound, 'the first seal started at ${held} B'
	// the log is due to rotate with its whole backlog unsealed: what a store of one log's
	// worth of bytes is when the first seal comes due
	ms.obj_pack.set_active_seal(1)
	mut jobs := 0
	mut most := i64(0)
	mut sealed_fg := i64(0)
	mut rot := false
	mut prev := os.file_size(log)
	for k := 0; k < 120 && !rot; k++ {
		job := jrun_bg_get(ms)
		if job != unsafe { nil } {
			jobs++
			mut b := i64(0)
			for i in 0 .. job.rr.count() {
				b += job.rr.read_len(i)
			}
			if b > most {
				most = b
			}
			jrun_seal_bg_wait(ms)
		}
		live := ms.obj_pack.run_live_bytes()
		fg := g_jrun_seals
		jsl_page_at(j, 1 + p * jsl_page, jsl_page)
		p++
		if g_jrun_seals > fg && live > sealed_fg {
			sealed_fg = live
		}
		jsl_bytes_kept(ms, 'drain page ${p}')
		sz := os.file_size(log)
		rot = sz < prev
		prev = sz
	}
	page_b := held / i64(p)
	eprintln('SEAL-LATE-212 drain: ${held} B unsealed at the first seal, ${jobs} jobs of at most ${most} B, ${g_jrun_bg_seals - bg0} background and ${g_jrun_seals - fg0} appending-thread seals (the log held at most ${sealed_fg} B before one), rotated ${rot}, ${p} pages')
	assert rot, 'the log never rotated'
	assert jobs >= 8, '${jobs} jobs: the backlog went in fewer, larger seals'
	assert most <= 2 * bound + 2 * page_b, 'a job took ${most} B, the bound is ${bound}'
	assert sealed_fg <= 3 * bound, 'the appending thread sealed a backlog of ${sealed_fg} B'
	n := p * jsl_page
	want := jsl_all(j, n)
	jsl_close(j)
	j2 := jsl_open(url)
	got := jsl_all(j2, n)
	for i, w in want {
		assert got[i] == w, 'record ${i + 1} after the reopen'
	}
	// (3) the reopened store's stream is sealed: one bound of new runs starts a seal
	ms = jsl_ms(j2)
	mut q := 0
	for jrun_bg_get(ms) == unsafe { nil } && q < 60 {
		jsl_page_at(j2, n + 1 + q * jsl_page, jsl_page)
		q++
	}
	eprintln('SEAL-LATE-212 reopened: a seal started at ${ms.obj_pack.run_log_bytes()} B of runs')
	assert jrun_bg_get(ms) != unsafe { nil }, 'no seal after ${q} pages of a reopened store'
	assert ms.obj_pack.run_log_bytes() < 4 * bound, 'the reopened store waited for its first bound again'
	jsl_close(j2)
	j3 := jsl_open(url)
	assert jsl_all(j3, n + q * jsl_page)[..n] == want
	jsl_close(j3)
}

fn test_many_small_runs_are_due_at_the_bound_212() {
	root := jsl_root('small')
	defer {
		jsl_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_seal_bytes = 4 * 1024
	g_jrun_seal_first = i64(1) << 30
	j := jsl_open('file://${root}/s')
	ms := jsl_ms(j)
	mut n := 0
	for jrun_bg_get(ms) == unsafe { nil } && n < jrun_seal_first_runs + 16 {
		n++
		jsl_page_at(j, n, 1)
	}
	eprintln('SEAL-LATE-212 small: a seal started at ${n} runs of one record, ${ms.obj_pack.run_log_bytes()} B')
	assert jrun_bg_get(ms) != unsafe { nil }, 'no seal at ${n} runs'
	assert n >= jrun_seal_first_runs, 'a seal started at ${n} runs'
	jsl_close(j)
}
