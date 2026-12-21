// vtest retry: 0
@[has_globals]
module store

// journal_run_seal_file_cap_226_test.v — https://github.com/cx-home/cx-platform-store/issues/226
// S0 (DESIGN-226): the active log's file is bounded under steady appends. A bulk append whose
// every background install finds a rest of one rest bound or more (jrun_rest_bound) never sealed
// that rest on the appending thread, and below jrun_steady_max() the appending thread never
// sealed at all: the log never rotated, and its file kept every byte written (48 M records: a
// 9 GB log, CXER1120 at the reopen). Here the file cap is 4 MiB and the seal bound 64 KiB; the
// worker is held at each job's start and let go once the log holds more than one rest bound past
// the job's records, so each install finds a rest >= jrun_rest_bound(). Asserted:
//   (i)   the log's end stays at most two caps and one flush during the append;
//   (ii)  after the close, the reopen reads every record;
//   (iii) the file after the close is at most one cap.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

const fc226_page = 200
const fc226_cap = i64(4 * 1024 * 1024)
// one flush past two caps: a page's records and a staged background seal's blobs
const fc226_flush = i64(2 * 1024 * 1024)
const fc226_cycles = 12
// the hard backstop (S6): two caps
const fc226_hard = 2 * fc226_cap

fn fc226_root(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_filecap226_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn fc226_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

fn fc226_close(j cx.Node) {
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
}

fn fc226_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

// fc226_page_at — one append-all of n row events from `from` (one parse a page)
fn fc226_page_at(j cx.Node, from int, n int) {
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

// fc226_every — the stream's span is 1..n and every payload names its own record
fn fc226_every(j cx.Node, n int, what string) {
	jj, _, _ := jrn_get_open(j)
	first, last := jrn_run_span(jj.store_id, jj.tenant, '')
	assert first == 1 && last == n, '${what}: span ${first}..${last}, want 1..${n}'
	for seq in 1 .. n + 1 {
		p, _ := jrn_run_payload_at(jj.store_id, jj.tenant, '', seq) or {
			panic('${what}: payload ${seq}')
		}
		assert p.contains('[id acct-${seq}]'), '${what}: payload ${seq}: ${p}'
	}
}

fn fc226_reset() {
	g_jrun_seal_bytes = 0
	g_jrun_seal_first = 0
	g_jrun_197_p5 = -1
	g_jrun_steady_max = 0
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	g_jrn_run_lane = false
	cxstore.pack_active_file_cap_set(0)
}

fn fc226_out(line string) {
	eprintln(line)
	out := os.getenv('CX_FC226_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn test_active_log_file_bounded_under_steady_appends_226() {
	root := fc226_root('cap')
	defer {
		fc226_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 64 * 1024
	g_jrun_seal_first = 64 * 1024
	cxstore.pack_active_file_cap_set(fc226_cap)
	url := 'file://${root}/s'
	j := fc226_open(url)
	ms := fc226_ms(j)
	log := os.join_path(root, 's', '.cxpack-active')
	rb := jrun_rest_bound()
	rs0, st0, bg0 := g_jrun_rest_seals, g_jrun_steady_seals, g_jrun_bg_seals
	// a held job that nothing lets go (a seal on the appending thread joins it) would hang the
	// test: a watchdog lets the worker go after 300 s and the test reads that as a red
	mut stop := &u64(unsafe { malloc(8) })
	unsafe {
		*stop = 0
	}
	mut dog := &u64(unsafe { malloc(8) })
	unsafe {
		*dog = 0
	}
	wd := spawn fn (stop &u64, dog &u64) {
		t0 := time.sys_mono_now()
		for stdatomic.load_u64(stop) == 0 {
			if time.sys_mono_now() - t0 > u64(300) * 1_000_000_000 {
				stdatomic.store_u64(dog, 1)
				stdatomic.store_u64(&g_jrun_bg_hold, 0)
				return
			}
			time.sleep(20 * time.millisecond)
		}
	}(stop, dog)
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	mut p := 0
	mut rot := 0
	mut prev := i64(0)
	mut most := i64(0)
	mut released := 0
	mut last_job := voidptr(0)
	mut base := i64(0)
	t0 := time.sys_mono_now()
	for p < 4000 && released < fc226_cycles && stdatomic.load_u64(dog) == 0 {
		fc226_page_at(j, 1 + p * fc226_page, fc226_page)
		p++
		e := ms.obj_pack.log_end()
		if e < prev {
			rot++
		}
		if e > most {
			most = e
		}
		prev = e
		job := jrun_bg_get(ms)
		if job == unsafe { nil } {
			continue
		}
		if voidptr(job) != last_job {
			last_job = voidptr(job)
			base = ms.obj_pack.run_live_bytes()
		}
		// let the job go once the log holds more than one rest bound past its records: its
		// install (the next flush) finds a rest >= jrun_rest_bound()
		if ms.obj_pack.run_live_bytes() >= base + rb + rb / 4 {
			stdatomic.store_u64(&g_jrun_bg_hold, 0)
			jrun_seal_bg_wait(ms)
			stdatomic.store_u64(&g_jrun_bg_hold, 1)
			released++
		}
	}
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	n := p * fc226_page
	ms_t := f64(time.sys_mono_now() - t0) / 1e6
	rs := g_jrun_rest_seals - rs0
	st := g_jrun_steady_seals - st0
	bg := g_jrun_bg_seals - bg0
	fc226_out('FILE-CAP-226 append: ${n} records (${p} pages), ${released} held jobs let go, ${bg} background seals, ${rs} rest seals, ${st} steady seals, ${rot} rotations, log end at most ${most} B (cap ${fc226_cap} B, bar ${fc226_hard + fc226_flush} B), ${ms_t:.0f} ms, watchdog ${stdatomic.load_u64(dog)}')
	assert stdatomic.load_u64(dog) == 0, 'the watchdog let a held job go: the append hung on it'
	assert released == fc226_cycles, '${released} jobs let go in ${p} pages, want ${fc226_cycles}'
	// (i)
	assert most <= fc226_hard + fc226_flush, '(i) the log end reached ${most} B (${f64(most) / f64(fc226_cap):.2f} caps) with ${rot} rotations: the file is not bounded'
	assert rot >= 1, '(i) the log never rotated (end at most ${most} B)'
	fc226_close(j)
	stdatomic.store_u64(stop, 1)
	wd.wait()
	// (iii)
	sz := i64(os.file_size(log))
	fc226_out('FILE-CAP-226 close: .cxpack-active ${sz} B (cap ${fc226_cap} B)')
	assert sz <= fc226_cap, '(iii) the closed log is ${sz} B, past the cap ${fc226_cap} B'
	// (ii)
	j2 := fc226_open(url)
	fc226_every(j2, n, 'reopened')
	fc226_close(j2)
}

// (iv) DESIGN-226 point 2, the job that never installs: the worker held from the first job on,
// the file passes one cap with that job in flight (no install, so no cap seal) and reaches the
// hard backstop (S6: two caps), where the appending thread's seal joins the job and
// the log rotates. A thread lets the held job go once the log's end is past the backstop and
// still for 300 ms (the seal waits on it there); store main's log goes on growing (the loop stops
// at three caps)
fn test_two_caps_join_the_job_in_flight_226() {
	root := fc226_root('two')
	defer {
		fc226_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 64 * 1024
	g_jrun_seal_first = 64 * 1024
	cxstore.pack_active_file_cap_set(fc226_cap)
	url := 'file://${root}/s'
	j := fc226_open(url)
	ms := fc226_ms(j)
	stdatomic.store_u64(&g_jrun_bg_hold, 1)
	mut stop := &u64(unsafe { malloc(8) })
	unsafe {
		*stop = 0
	}
	lt := spawn fn (stop &u64, ms &MemStore) bool {
		t0 := time.sys_mono_now()
		mut last := i64(-1)
		mut since := time.sys_mono_now()
		for stdatomic.load_u64(stop) == 0 {
			e := ms.obj_pack.log_end()
			if e != last {
				last = e
				since = time.sys_mono_now()
			} else if e >= fc226_hard && time.sys_mono_now() - since > u64(300) * 1_000_000 {
				stdatomic.store_u64(&g_jrun_bg_hold, 0)
				return true
			}
			if time.sys_mono_now() - t0 > u64(120) * 1_000_000_000 {
				stdatomic.store_u64(&g_jrun_bg_hold, 0)
				return false
			}
			time.sleep(2 * time.millisecond)
		}
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		return false
	}(stop, ms)
	mut p := 0
	mut rot := 0
	mut prev := i64(0)
	mut most := i64(0)
	for p < 4000 && rot == 0 && most < 3 * fc226_cap {
		fc226_page_at(j, 1 + p * fc226_page, fc226_page)
		p++
		e := ms.obj_pack.log_end()
		if e < prev {
			rot++
		}
		if e > most {
			most = e
		}
		prev = e
	}
	stdatomic.store_u64(stop, 1)
	at_two := lt.wait()
	stdatomic.store_u64(&g_jrun_bg_hold, 0)
	n := p * fc226_page
	fc226_out('FILE-CAP-226 two caps: ${n} records (${p} pages), held job let go at the backstop: ${at_two}, ${rot} rotations, log end at most ${most} B (bar ${fc226_hard + fc226_flush} B)')
	assert at_two, '(iv) the log never reached two caps in ${p} pages (end at most ${most} B)'
	assert rot >= 1, '(iv) no rotation: the log end reached ${most} B (${f64(most) / f64(fc226_cap):.2f} caps) with a job in flight'
	assert most <= fc226_hard + fc226_flush, '(iv) the log end reached ${most} B'
	fc226_close(j)
	j2 := fc226_open(url)
	fc226_every(j2, n, 'two caps reopened')
	fc226_close(j2)
}

fn fc226_open_d(url string, durability string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string(durability))])
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t'), opts]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

// (v) S1b (design-store226b's judgement, gap 2): the cap's bound with a checkpoint in flight. The
// refs floor lowered so a flush begins a checkpoint job, which waits at its start (g_ckpt_gate)
// while the appends go on: the log passes two caps; a thread lets the checkpoint go once the
// log's end is past the hard backstop and still (a join there waits on it). Green: the log rotates at most two caps
// and one flush; red (the cap branch under ckpt_job == nil): no rotation, the loop stops at three
fn test_two_caps_join_a_checkpoint_in_flight_226() {
	root := fc226_root('ckpt')
	defer {
		fc226_reset()
		stdatomic.store_u64(&g_ckpt_gate, 0)
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 64 * 1024
	g_jrun_seal_first = 64 * 1024
	cxstore.pack_active_file_cap_set(fc226_cap)
	url := 'file://${root}/s'
	j := fc226_open_d(url, 'background')
	mut ms := fc226_ms(j)
	ms.refs_floor = 1
	stdatomic.store_u64(&g_ckpt_gate, 1)
	mut stop := &u64(unsafe { malloc(8) })
	unsafe {
		*stop = 0
	}
	// the checkpoint is let go only once the appending thread waits on it: the log's end past the
	// hard backstop and still for 300 ms (a join). Let go earlier, the checkpoint would end by itself and
	// the cap branch would rotate the log whether or not the flush joins it
	lt := spawn fn (stop &u64, ms &MemStore) bool {
		t0 := time.sys_mono_now()
		mut last := i64(-1)
		mut since := time.sys_mono_now()
		for stdatomic.load_u64(stop) == 0 {
			e := ms.obj_pack.log_end()
			if e != last {
				last = e
				since = time.sys_mono_now()
			} else if e >= fc226_hard && time.sys_mono_now() - since > u64(300) * 1_000_000 {
				stdatomic.store_u64(&g_ckpt_gate, 0)
				return true
			}
			if time.sys_mono_now() - t0 > u64(120) * 1_000_000_000 {
				stdatomic.store_u64(&g_ckpt_gate, 0)
				return false
			}
			time.sleep(2 * time.millisecond)
		}
		stdatomic.store_u64(&g_ckpt_gate, 0)
		return false
	}(stop, ms)
	mut p := 0
	mut rot := 0
	mut prev := i64(0)
	mut most := i64(0)
	mut in_flight := 0
	for p < 4000 && rot == 0 && most < 3 * fc226_cap {
		fc226_page_at(j, 1 + p * fc226_page, fc226_page)
		p++
		if ms.ckpt_job != unsafe { nil } {
			in_flight++
		}
		e := ms.obj_pack.log_end()
		if e < prev {
			rot++
		}
		if e > most {
			most = e
		}
		prev = e
	}
	stdatomic.store_u64(stop, 1)
	at_two := lt.wait()
	stdatomic.store_u64(&g_ckpt_gate, 0)
	n := p * fc226_page
	fc226_out('FILE-CAP-226 checkpoint in flight: ${n} records (${p} pages), ${in_flight} pages with a checkpoint in flight, checkpoint let go by a join at the backstop: ${at_two}, ${rot} rotations, log end at most ${most} B (bar ${fc226_hard + fc226_flush} B)')
	assert in_flight > 0, '(v) no checkpoint was in flight'
	assert rot >= 1, '(v) no rotation: the log end reached ${most} B (${f64(most) / f64(fc226_cap):.2f} caps) with a checkpoint in flight'
	assert most <= fc226_hard + fc226_flush, '(v) the log end reached ${most} B'
	assert at_two, '(v) the checkpoint was not let go by a join at two caps'
	fc226_close(j)
	j2 := fc226_open_d(url, 'background')
	fc226_every(j2, n, 'checkpoint reopened')
	fc226_close(j2)
}

// (vi) one page larger than two caps (design-store226b's judgement): its own flush takes the log
// past two caps with no job installed; it is sealed there (no job in flight, or the job joined),
// the log rotates, and the reopen counts every record
fn test_one_page_past_two_caps_226() {
	root := fc226_root('page')
	defer {
		fc226_reset()
		os.rmdir_all(root) or {}
	}
	g_jrun_197_p5 = 1
	g_jrun_seal_bytes = 64 * 1024
	g_jrun_seal_first = 64 * 1024
	// a batch holds at most 65,536 events (~8.5 MB here): a 2 MiB cap puts one page past two caps
	cap := i64(2 * 1024 * 1024)
	cxstore.pack_active_file_cap_set(cap)
	url := 'file://${root}/s'
	j := fc226_open(url)
	ms := fc226_ms(j)
	// a small page first, so the store has its runs; then one page of 60,000 records
	fc226_page_at(j, 1, fc226_page)
	e0 := ms.obj_pack.log_end()
	big := 60000
	fc226_page_at(j, 1 + fc226_page, big)
	e1 := ms.obj_pack.log_end()
	fc226_page_at(j, 1 + fc226_page + big, fc226_page)
	e2 := ms.obj_pack.log_end()
	n := 2 * fc226_page + big
	fc226_out('FILE-CAP-226 one page past two caps: ${big} records in one page, log end ${e0} -> ${e1} -> ${e2} B (2 caps ${2 * cap} B)')
	assert e1 <= 2 * cap || e2 <= 2 * cap, '(vi) the log end stayed past two caps: ${e1} then ${e2} B'
	fc226_close(j)
	j2 := fc226_open(url)
	fc226_every(j2, n, 'one page reopened')
	fc226_close(j2)
}
