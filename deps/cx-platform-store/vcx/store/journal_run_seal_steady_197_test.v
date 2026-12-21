// vtest retry: 0
@[has_globals]
module store

// journal_run_seal_steady_197_test.v — cx-platform-store#197 P5: no run seal on the appending
// thread under steady appends. When a background job installs and the log still holds runs,
// the next job starts on them at once; the appending thread seals only past a bound on
// unsealed bytes (jrun_steady_max); the close adopts a finished job and lets a running one go.
//   (1) the steady-append row at 192,000 records (pages of 200, the store's own bounds), the
//       worker keeping up: the log rotates, and the appending thread's only seals are the rests
//       under one seal bound at the rotations (design-store216d 09:16 ET 12-17, choice (b));
//       CX_STORE_197_P5=0 (g_jrun_197_p5 = 0) prints the control; every record reads back;
//   (2) a burst (the worker held): no seal on the appending thread below the cap
//       (jrun_steady_max), the log at most the cap and one rotation; past the cap the appending
//       thread seals every unsealed run;
//   (3) a kill between a job's end and its adoption: the store copied then opens with every
//       record (the job's records are still the log's);
//   (4) a close during a job: it does not wait for the worker, the job's records stay in the
//       log, and the reopen reads every record.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

const jss_page = 200

fn jss_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_steady197_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn jss_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn jss_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn jss_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// jss_page_at — one append-all of n row events from `from` (one parse a page)
fn jss_page_at(j cx.Node, from int, n int) {
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	mut sb := []string{cap: n}
	for i in from .. from + n {
		sb << '[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]'
	}
	evs := (cx.parse(sb.join(' ')) or { panic('parse') }).elements
	assert evs.len == n
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

// jss_count — the stream's span is 1..n and the first, a middle and the last payloads read
fn jss_count(j cx.Node, n int, what string) {
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	assert first == 1 && last == n, '${what}: span ${first}..${last}, want 1..${n}'
	for seq in [1, n / 2, n] {
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or {
			panic('${what}: payload ${seq}')
		}
		assert p.contains('[id acct-${seq}]'), '${what}: payload ${seq}: ${p}'
	}
}

// jss_every — every payload 1..n names its own record
fn jss_every(j cx.Node, n int, what string) {
	jj, _, _ := jrn_get_open(j)
	for seq in 1 .. n + 1 {
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or {
			panic('${what}: payload ${seq}')
		}
		assert p.contains('[id acct-${seq}]'), '${what}: payload ${seq}: ${p}'
	}
}

fn jss_reset() {
	g_jrun_seal_bytes = 0
	g_jrun_seal_first = 0
	g_jrun_197_p5 = -1
	g_jrun_steady_max = 0
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	g_jrn_run_lane = false
}

fn jss_copy_dir(from string, to string) {
	os.mkdir_all(to) or { panic(err) }
	for f in os.ls(from) or { panic(err) } {
		src := os.join_path(from, f)
		dst := os.join_path(to, f)
		if os.is_dir(src) {
			jss_copy_dir(src, dst)
		} else {
			os.cp(src, dst) or { panic(err) }
		}
	}
}

// (1) the steady-append row (design-store216d 09:16 ET 12-17, choice (b)): where the worker
// keeps up, a due log rotates; the appending thread's only seals are the rests under one seal
// bound at the rotations (none past the cap). The control (P5 off) prints the same counts.
fn test_steady_appends_rotate_with_small_rests_on_the_appending_thread_197() {
	root := jss_root('row')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	n := 192000
	for on in [false, true] {
		g_jrun_197_p5 = if on { i8(1) } else { i8(0) }
		url := 'file://${root}/s${on}'
		j := jss_open(url)
		ms := jss_ms(j)
		log := os.join_path(root, 's${on}', '.cxpack-active')
		fg0, bg0, st0, rs0 := g_jrun_seals, g_jrun_bg_seals, g_jrun_steady_seals, g_jrun_rest_seals
		g_jrun_rest_max = 0
		mut rot := 0
		mut prev := u64(0)
		mut biggest := u64(0)
		t0 := time.sys_mono_now()
		for p in 0 .. n / jss_page {
			jss_page_at(j, 1 + p * jss_page, jss_page)
			sz := os.file_size(log)
			if sz < prev {
				rot++
			}
			if sz > biggest {
				biggest = sz
			}
			prev = sz
		}
		ms_t := f64(time.sys_mono_now() - t0) / 1e6
		fg := g_jrun_seals - fg0
		bg := g_jrun_bg_seals - bg0
		st := g_jrun_steady_seals - st0
		rs := g_jrun_rest_seals - rs0
		eprintln('SEAL-STEADY-197 row: ${n} records, P5 ${on}: ${fg} appending-thread seals (${rs} rests, the largest ${g_jrun_rest_max} B; ${st} past the cap), ${bg} background seals, ${rot} rotations, the log at most ${biggest} B, ${ms_t:.0f} ms, ${ms.obj_pack.run_log_bytes()} B of runs unsealed at the end')
		assert bg > 0, 'P5 ${on}: no background seal in ${n} records'
		if on {
			assert st == 0, '${st} seals past the cap: the worker did not keep up'
			assert fg == rs, '${fg} appending-thread seals, ${rs} of them rests'
			assert g_jrun_rest_max < jrun_rest_bound(), 'a rest of ${g_jrun_rest_max} B sealed on the appending thread'
			assert rot >= 1, 'the log never rotated'
			assert rs <= rot + 1, '${rs} rest seals for ${rot} rotations'
		}
		jss_count(j, n, 'P5 ${on} open')
		jss_close(j)
		j2 := jss_open(url)
		jss_every(j2, n, 'P5 ${on} reopened')
		jss_close(j2)
	}
}

// (2) past the bound: the worker held, the appends go on; the flush that finds more than
// jrun_steady_max() bytes of unsealed runs seals them all on the appending thread (once the
// held job is let go), and the log holds none after
fn test_past_the_bound_the_appending_thread_seals_197() {
	root := jss_root('bound')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	g_jrun_steady_max = 256 * 1024
	url := 'file://${root}/s'
	j := jss_open(url)
	ms := jss_ms(j)
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	mut p := 0
	for jrun_bg_get(ms) == unsafe { nil } {
		assert p < 200, 'no job began'
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
	}
	// the job is held at its start: the appends go on past the bound; a thread lets the job
	// go once the appending thread's seal began (it joins the job first)
	st0 := g_jrun_steady_seals
	fg0 := g_jrun_seals
	mut log_most := u64(0)
	spawn fn (st0 u64) {
		for g_jrun_steady_seals == st0 {
			time.sleep(time.millisecond)
		}
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
	}(st0)
	mut most := i64(0)
	for g_jrun_steady_seals == st0 {
		assert p < 400, 'no seal past the bound'
		b := ms.obj_pack.run_log_bytes()
		if b > most {
			most = b
		}
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
		lz := os.file_size(os.join_path(root, 's', '.cxpack-active'))
		if lz > log_most {
			log_most = lz
		}
	}
	log := os.join_path(root, 's', '.cxpack-active')
	eprintln('SEAL-STEADY-197 bound: the appending thread sealed past ${g_jrun_steady_max} B with ${most} B unsealed before the last page, ${ms.obj_pack.run_log_bytes()} B after; ${g_jrun_seals - fg0 - 1} seals before it; the log at most ${log_most} B')
	assert most <= g_jrun_steady_max, 'a flush found ${most} B unsealed and did not seal'
	assert g_jrun_seals - fg0 == 1, 'the appending thread sealed below the cap'
	assert log_most <= u64(g_jrun_steady_max + cxstore.pack_active_seal_bytes), 'the log reached ${log_most} B (the cap and one rotation: ${g_jrun_steady_max + cxstore.pack_active_seal_bytes})'
	assert ms.obj_pack.run_log_bytes() < 64 * 1024, 'the seal past the bound left ${ms.obj_pack.run_log_bytes()} B'
	n := p * jss_page
	jss_count(j, n, 'bound')
	jss_close(j)
	j2 := jss_open(url)
	jss_every(j2, n, 'bound reopened')
	jss_close(j2)
}

// (3) a kill between a job's end and its adoption: the store as it is on disk then (copied)
// opens with every record
fn test_a_kill_between_a_jobs_end_and_its_adoption_loses_nothing_197() {
	root := jss_root('kill')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	url := 'file://${root}/s'
	j := jss_open(url)
	ms := jss_ms(j)
	mut p := 0
	mut adopted := 0
	for adopted < 3 {
		assert p < 400, 'three jobs were not adopted'
		bg := g_jrun_bg_seals
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
		if g_jrun_bg_seals > bg {
			adopted++
		}
	}
	for jrun_bg_get(ms) == unsafe { nil } {
		assert p < 600, 'no job began after the third'
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
	}
	jrun_seal_bg_wait(ms) // the job ended; the next flush would adopt it
	assert jrun_bg_get(ms) != unsafe { nil }
	n := p * jss_page
	kill := os.join_path(root, 'killed')
	jss_copy_dir(os.join_path(root, 's'), kill)
	eprintln('SEAL-STEADY-197 kill: copied at ${n} records with a finished job not adopted (${ms.obj_pack.run_count()} run records in the log)')
	jss_close(j)
	j2 := jss_open('file://${kill}')
	jss_every(j2, n, 'killed copy')
	jss_close(j2)
}

// (4) a close during a job: the worker is held for 1.5 s; the close returns long before, the
// job's records stay in the log, and the reopen reads every record
fn test_a_close_during_a_job_does_not_wait_for_it_197() {
	root := jss_root('close')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	url := 'file://${root}/s'
	j := jss_open(url)
	ms := jss_ms(j)
	mut p := 0
	mut adopted := 0
	for adopted < 6 {
		assert p < 600, 'six jobs were not adopted'
		bg := g_jrun_bg_seals
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
		if g_jrun_bg_seals > bg {
			adopted++
		}
	}
	// the next job is held at its start
	for jrun_bg_get(ms) != unsafe { nil } {
		jrun_seal_bg_wait(ms)
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
	}
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	for jrun_bg_get(ms) == unsafe { nil } {
		assert p < 900, 'no job began'
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
	}
	n := p * jss_page
	runs := ms.obj_pack.run_count()
	spawn fn () {
		time.sleep(1500 * time.millisecond)
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
	}()
	left0 := g_jrun_close_left
	t0 := time.sys_mono_now()
	jss_close(j)
	close_ms := f64(time.sys_mono_now() - t0) / 1e6
	eprintln('SEAL-STEADY-197 close: ${n} records, ${runs} run records in the log, a held job: the close took ${close_ms:.1f} ms, left ${g_jrun_close_left - left0}')
	assert g_jrun_close_left - left0 == 1, 'the close did not let the running job go'
	assert close_ms < 1000, 'the close waited ${close_ms:.0f} ms for the held job'
	j2 := jss_open(url)
	ms2 := jss_ms(j2)
	assert ms2.obj_pack.run_count() > 0, "the job's records are not in the log"
	jss_every(j2, n, 'reopened after the close')
	// the store goes on: more pages, a close, a reopen
	for q in 0 .. 20 {
		jss_page_at(j2, n + 1 + q * jss_page, jss_page)
	}
	jss_close(j2)
	time.sleep(1600 * time.millisecond) // the held worker of the first open ends
	j3 := jss_open(url)
	jss_every(j3, n + 20 * jss_page, 'reopened twice')
	jss_close(j3)
}

// (5) rule 7 (DESIGN-197 addendum 2): the spec's two numbers, and the close at its bound — a
// close whose unsealed rest is at the bound seals it (the log rotates), one past it leaves the
// rest in the log (the bound scaled by g_jrun_close_rest to the case's own rest)
fn test_the_close_seals_a_rest_at_its_bound_and_leaves_one_past_it_197() {
	assert jrun_steady_cap == i64(128) * 1024 * 1024
	assert jrun_close_rest_cap == i64(4) * 1024 * 1024
	g_jrun_197_p5 = 1
	assert jrun_steady_max() == jrun_steady_cap
	assert jrun_close_rest() == jrun_close_rest_cap
	root := jss_root('closerest')
	defer {
		jss_reset()
		g_jrun_close_rest = 0
		os.rmdir_all(root) or {}
	}
	for over in [false, true] {
		g_jrun_seal_bytes = 32 * 1024
		g_jrun_seal_first = 32 * 1024
		url := 'file://${root}/s${over}'
		j := jss_open(url)
		mut ms := jss_ms(j)
		mut p := 0
		mut adopted := 0
		for adopted < 8 {
			assert p < 600, 'eight jobs were not adopted'
			bg := g_jrun_bg_seals
			jss_page_at(j, 1 + p * jss_page, jss_page)
			p++
			if g_jrun_bg_seals > bg {
				adopted++
			}
		}
		// the job in flight, if any, ends and is adopted (what the close would do first); one
		// page more stays unsealed: the rest the close finds
		jrun_seal_bg_join(mut ms) or { panic(err) }
		g_jrun_seal_bytes = i64(1) << 30 // no new job: the rest stays as it is
		g_jrun_seal_first = i64(1) << 30
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
		jrun_seal_bg_join(mut ms) or { panic(err) }
		g_jrun_seal_bytes = 32 * 1024 // the close's dead-runs test reads the case's bound
		g_jrun_seal_first = 32 * 1024
		rest := ms.obj_pack.run_live_bytes()
		dead, _ := ms.obj_pack.runs_dead_live()
		g_jrun_close_rest = if over { rest - 1 } else { rest }
		cs0, left0 := g_jrun_close_seals, g_jrun_close_rest_left
		n := p * jss_page
		jss_close(j)
		sealed := g_jrun_close_seals - cs0
		left := g_jrun_close_rest_left - left0
		eprintln('SEAL-STEADY-197 close rest: ${n} records, rest ${rest} B, dead ${dead} B, the bound ${g_jrun_close_rest} B: close seals ${sealed}, rests left ${left}')
		assert dead >= rest && rest > 0, 'the case did not reach a close that seals (dead ${dead}, rest ${rest})'
		if over {
			assert sealed == 0 && left == 1, 'a rest one byte past the bound was sealed'
		} else {
			assert sealed == 1 && left == 0, 'a rest at the bound was not sealed'
		}
		g_jrun_close_rest = 0
		j2 := jss_open(url)
		ms2 := jss_ms(j2)
		if over {
			assert ms2.obj_pack.run_count() > 0, 'the rest left is not in the log'
		}
		jss_every(j2, n, 'close rest, over ${over}')
		jss_close(j2)
	}
}

fn jss_open_d(url string, durability string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string(durability))])
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t'), opts]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

// jss_debt — a store closed with a held job: its records stay in the log (the debt an open
// drains); answers the records written
fn jss_debt(url string) int {
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	j := jss_open(url)
	ms := jss_ms(j)
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	mut p := 0
	for jrun_bg_get(ms) == unsafe { nil } || p < 12 {
		assert p < 400, 'no job began'
		jss_page_at(j, 1 + p * jss_page, jss_page)
		p++
	}
	left0 := g_jrun_close_left
	jss_close(j)
	assert g_jrun_close_left - left0 == 1
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	time.sleep(300 * time.millisecond) // the let-go worker ends
	return p * jss_page
}

// (6) design-store216d 09:35 ET 12-17 (a): an open with unsealed runs begins exactly one job; with
// no op, none is adopted; the close adopts it
fn test_an_open_begins_one_job_and_the_close_adopts_it_197() {
	root := jss_root('opendrain')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	url := 'file://${root}/s'
	n := jss_debt(url)
	oj0, bg0, ad0 := g_jrun_open_jobs, g_jrun_bg_seals, g_jrun_op_adopts
	j := jss_open(url)
	mut ms := jss_ms(j)
	assert g_jrun_open_jobs - oj0 == 1, 'the open began ${g_jrun_open_jobs - oj0} jobs'
	job := jrun_bg_get(ms)
	assert job != unsafe { nil }
	jrun_seal_bg_wait(ms)
	time.sleep(100 * time.millisecond)
	assert jrun_bg_get(ms) == job, 'another job began with no op'
	assert g_jrun_bg_seals == bg0 && g_jrun_op_adopts == ad0, 'a job was adopted with no op'
	jss_close(j)
	eprintln('SEAL-STEADY-197 open drain: ${n} records, the open began ${g_jrun_open_jobs - oj0} job, the close adopted ${g_jrun_bg_seals - bg0}')
	assert g_jrun_bg_seals - bg0 == 1, 'the close did not adopt the finished job'
	j2 := jss_open(url)
	jss_every(j2, n, 'open drain reopened')
	jss_close(j2)
}

// (7) design-store216d 09:35 ET 12-17 (b) + (ii): a read under a durability that syncs on the
// caller (barrier) leaves a finished job unadopted, the next write adopts it; under
// `background` the read's end adopts it and begins the next
fn test_a_read_adopts_only_where_it_syncs_nothing_197() {
	root := jss_root('readadopt')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	for d in ['barrier', 'background'] {
		url := 'file://${root}/s${d}'
		n := jss_debt(url)
		g_jrun_seal_bytes = 32 * 1024
		g_jrun_seal_first = 32 * 1024
		j := jss_open_d(url, d)
		mut ms := jss_ms(j)
		assert jrun_bg_get(ms) != unsafe { nil }, '${d}: the open began no job'
		jrun_seal_bg_wait(ms)
		bg0, ad0 := g_jrun_bg_seals, g_jrun_op_adopts
		h := journal_stdlib_builtin('journal-head', [j]) or { panic('head') }
		assert !is_err_value(h), '${d}: head ${render_canonical(h)}'
		read_adopted := g_jrun_bg_seals - bg0
		eprintln('SEAL-STEADY-197 read adopt ${d}: ${n} records, the read adopted ${read_adopted} (op adopts ${g_jrun_op_adopts - ad0})')
		if d == 'barrier' {
			assert read_adopted == 0, 'a read under barrier adopted a job'
			jss_page_at(j, n + 1, jss_page)
			assert g_jrun_bg_seals - bg0 == 1, 'the write after it did not adopt the job'
		} else {
			assert read_adopted == 1 && g_jrun_op_adopts - ad0 == 1, 'a read under background did not adopt the finished job'
			assert jrun_bg_get(ms) != unsafe { nil } || !store_jrun_holding(ms), 'no next job began'
		}
		jss_close(j)
		j2 := jss_open(url)
		jss_every(j2, n, '${d} reopened')
		jss_close(j2)
	}
}

// (8) design-store216d 10:01 ET 12-17: the rest threshold (jrun_rest_bound, the seal bound and at
// least 1 MiB). A job held at its begin, pages appended after it (the rest), the log made due;
// the install's flush seals a rest under the threshold on the appending thread (the log
// rotates), and starts the next job on a rest at or past it (no seal, no rotation)
fn test_the_rest_threshold_197() {
	root := jss_root('restth')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	for over in [false, true] {
		g_jrun_seal_bytes = 32 * 1024
		g_jrun_seal_first = 32 * 1024
		bound := jrun_rest_bound()
		assert bound == i64(1024) * 1024
		url := 'file://${root}/s${over}'
		j := jss_open(url)
		mut ms := jss_ms(j)
		stdatomic.store_u64(&g_jrun_bg_hold, 1)
		mut p := 0
		for jrun_bg_get(ms) == unsafe { nil } {
			assert p < 400, 'no job began'
			jss_page_at(j, 1 + p * jss_page, jss_page)
			p++
		}
		base := ms.obj_pack.run_live_bytes()
		mut page_b := i64(0)
		for {
			rest := ms.obj_pack.run_live_bytes() - base
			if over && rest >= bound {
				break
			}
			if !over && rest + 3 * page_b >= bound {
				break
			}
			b0 := ms.obj_pack.run_live_bytes()
			jss_page_at(j, 1 + p * jss_page, jss_page)
			p++
			page_b = ms.obj_pack.run_live_bytes() - b0
		}
		rest := ms.obj_pack.run_live_bytes() - base
		ms.obj_pack.set_active_seal(1) // the log is due to rotate at the next flush
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		jrun_seal_bg_wait(ms)
		rs0, bg0 := g_jrun_rest_seals, g_jrun_bg_seals
		log := os.join_path(root, 's${over}', '.cxpack-active')
		sz0 := os.file_size(log)
		jss_page_at(j, 1 + p * jss_page, 1)
		n := p * jss_page + 1
		sealed := g_jrun_rest_seals - rs0
		rotated := os.file_size(log) < sz0
		eprintln('SEAL-STEADY-197 rest threshold: a rest of ${rest} B (threshold ${bound} B), over ${over}: the install ${g_jrun_bg_seals - bg0}, rest seals ${sealed}, rotated ${rotated}, a next job ${jrun_bg_get(ms) != unsafe { nil }}')
		assert g_jrun_bg_seals - bg0 == 1, 'the finished job was not installed'
		if over {
			assert sealed == 0 && !rotated, 'a rest past the threshold sealed on the appending thread'
			assert jrun_bg_get(ms) != unsafe { nil }, 'no next job on a rest past the threshold'
		} else {
			assert sealed == 1 && rotated, 'a rest under the threshold did not seal and rotate'
		}
		jss_close(j)
		j2 := jss_open(url)
		jss_every(j2, n, 'rest threshold, over ${over}')
		jss_close(j2)
	}
}

__global g_jss_fr_done = u64(0)

fn jss_fr_watchdog() {
	for _ in 0 .. 600 {
		if stdatomic.load_u64(&g_jss_fr_done) == 1 {
			return
		}
		time.sleep(100 * time.millisecond)
	}
	eprintln('FAIL: the exit of an op holding a free cold read did not return in 60 s (its adopt waits for its own free read)')
	exit(3)
}

// (9) pv125-p4g 12-17 (for v#125): an op that lets the op-lock go holding a free cold read (the
// append's spec head registers one when it reads a cold lineage stack) adopts no job at that exit.
// The adopt's seal join flushes, the flush can retire a cold stack, and the retire waits for every
// free reader, this thread's own too: journal_zero_ahead_213 hung on box-p in it (P5 on, 45948782).
// The next op's end adopts the job.
fn test_an_op_holding_a_free_read_adopts_nothing_at_its_exit_197() {
	root := jss_root('freeread')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	url := 'file://${root}/s'
	n := jss_debt(url)
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	j := jss_open_d(url, 'background')
	mut ms := jss_ms(j)
	assert jrun_bg_get(ms) != unsafe { nil }, 'the open began no job'
	jrun_seal_bg_wait(ms)
	stdatomic.store_u64(&g_jss_fr_done, 0)
	spawn jss_fr_watchdog()
	ad0 := g_jrun_op_adopts
	store_lock_enter(mut ms)
	assert cold_free_read_enter(), 'an image is being closed'
	store_lock_exit(mut ms)
	held := g_jrun_op_adopts - ad0
	cold_free_read_exit()
	stdatomic.store_u64(&g_jss_fr_done, 1)
	eprintln('SEAL-STEADY-197 free read: ${n} records, the exit holding a free read adopted ${held}')
	assert held == 0, 'the exit of an op holding a free read adopted ${held} job'
	jss_page_at(j, n + 1, jss_page)
	assert g_jrun_op_adopts - ad0 == 1, 'the next op did not adopt the finished job'
	jss_close(j)
	j2 := jss_open(url)
	jss_every(j2, n + jss_page, 'free read reopened')
	jss_close(j2)
}

// (10) pv125-p4g 12-17 (for v#125): an op that lets the op-lock go holding the active log's
// zeroing (the flusher takes it under the lock and writes it after its exit) adopts no job at
// that exit: the adopt appends the seal's blobs, and an append waits for that zeroing (the drain
// row hung in it on box-p, P5 on f40771a1). The next op's end adopts the job.
fn test_an_op_holding_the_zeroing_adopts_nothing_at_its_exit_197() {
	root := jss_root('zeroing')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	url := 'file://${root}/s'
	n := jss_debt(url)
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	// the setup takes a zeroing every time (pv125-p4i 12-17): durability `none` runs no flusher, so
	// none keeps the zeros ahead; the open's job is held while the zeros go on and a page reopens
	// the log for them, and so it is not staged by that page's flush. With the job finished, no
	// zero has been written past the page and the zeroing is due.
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	j := jss_open_d(url, 'none')
	mut ms := jss_ms(j)
	assert jrun_bg_get(ms) != unsafe { nil }, 'the open began no job'
	store_lock_enter(mut ms)
	ms.obj_pack.set_zero_ahead(cxstore.pack_active_reserve)
	jss_page_at(j, n + 1, jss_page)
	store_lock_exit(mut ms)
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	jrun_seal_bg_wait(ms)
	stdatomic.store_u64(&g_jss_fr_done, 0)
	spawn jss_fr_watchdog()
	ad0 := g_jrun_op_adopts
	store_lock_enter(mut ms)
	mut z := ms.obj_pack.zero_ahead_take()
	if z == unsafe { nil } {
		// set_zero_ahead is macOS only: elsewhere the log keeps no zeros ahead and none is due
		store_lock_exit(mut ms)
		stdatomic.store_u64(&g_jss_fr_done, 1)
		eprintln('SEAL-STEADY-197 zeroing: NOT REACHED, no zeroing due to take in this setup')
		$if macos {
			assert false, 'a log with zeros ahead set and none written took no zeroing'
		}
		jss_close(j)
		return
	}
	store_lock_exit(mut ms)
	held := g_jrun_op_adopts - ad0
	z.run()
	stdatomic.store_u64(&g_jss_fr_done, 1)
	eprintln('SEAL-STEADY-197 zeroing: ${n} records, the exit holding the zeroing adopted ${held}')
	assert held == 0, 'the exit of an op holding the zeroing adopted ${held} job'
	jss_page_at(j, n + jss_page + 1, jss_page)
	assert g_jrun_op_adopts - ad0 == 1, 'the next op did not adopt the finished job'
	jss_close(j)
	j2 := jss_open(url)
	jss_every(j2, n + 2 * jss_page, 'zeroing reopened')
	jss_close(j2)
}

// (11) pv125-p4h 12-17 (for v#125): a seal outside an op (store_cxpack_seal_log, as #213's
// background-close case calls it) stages a finished job: the stage holds the job directory's read
// lock while it puts the seal's blobs, and each put's lock exit is the outermost one. That exit
// adopts nothing: an adopt there joins the same job, and its install waits for the directory's
// write lock, which this thread's own stage holds (store_batch_05 hung in it on box-p, P5 on
// 9c34855b, 19:2x ET 12-17).
fn test_a_seal_outside_an_op_adopts_nothing_while_it_stages_197() {
	root := jss_root('stage')
	defer {
		jss_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	url := 'file://${root}/s'
	n := jss_debt(url)
	g_jrun_seal_bytes = 32 * 1024
	g_jrun_seal_first = 32 * 1024
	j := jss_open_d(url, 'background')
	mut ms := jss_ms(j)
	assert jrun_bg_get(ms) != unsafe { nil }, 'the open began no job'
	jrun_seal_bg_wait(ms)
	stdatomic.store_u64(&g_jss_fr_done, 0)
	spawn jss_fr_watchdog()
	ad0 := g_jrun_op_adopts
	store_cxpack_seal_log(mut ms) or { panic(err) }
	held := g_jrun_op_adopts - ad0
	stdatomic.store_u64(&g_jss_fr_done, 1)
	eprintln('SEAL-STEADY-197 stage: ${n} records, the seal outside an op returned; its puts adopted ${held}')
	assert held == 0, 'a put inside the stage adopted ${held} job'
	jss_close(j)
	j2 := jss_open(url)
	jss_every(j2, n, 'stage reopened')
	jss_close(j2)
}
