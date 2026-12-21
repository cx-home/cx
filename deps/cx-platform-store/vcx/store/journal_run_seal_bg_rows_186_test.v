// vtest retry: 0
module store

// journal_run_seal_bg_rows_186_test.v — https://github.com/cx-home/cx-platform-store/issues/186,
// the store judge's condition 2 (design-store151t, the comment after the design): the
// background seal's row at 12,000 / 96,000 / 768,000 laned records, with no erased address and
// with 64,000 (none of them in the log), three rounds, read against store main. The same file
// runs on both arms (it uses nothing the fix added).
//
// One background job holds at most one active log (cxstore pack_active_seal_bytes, 8 MB), so
// the row is the store's own: n records appended in pages of 1,000 with the default seal bound
// (background seals come due on the flushes and run beside the appends), then the close (it
// joins the last job). Printed (a read, not asserted), the middle of three rounds:
//   SEAL-BG-ROW-186 <n> records <e> erased: <ms> ms appends + close, <k> background seals,
//     <ms> ms in their workers, <B> B on the appending thread
// On store main each background seal's start copies the erased set on the appending thread.
// CX_S186_ROWS=a,b,c to change the sizes (default 12,000); CX_S186_ERASED=a,b the erased
// counts (default 0,64000); CX_S186_ROUNDS=n the rounds (default 3; 1 for rounds a caller
// interleaves across arms).
import code { caps_set_all, effects_trace_disable, is_err_value, render_canonical }
import crypto.sha256
import cx
import cxstore
import os
import time

#include <mach/mach.h>

struct C.mach_task_basic_info {
	virtual_size      u64
	resident_size     u64
	resident_size_max u64
}

fn C.mach_task_self() u32
fn C.task_info(task u32, flavor int, info voidptr, count &u32) int

// the core's dead-stack scrub (cx-core-code vcx/code/cx_stack_guard.c)
fn C.cx_stack_scrub_kept(n usize)

// s186r_scrub_bytes — the core's own size at a call's entry (eval_stack_guard.c.v fold_scrub_bytes)
const s186r_scrub_bytes = usize(256 * 1024)

// ── https://github.com/cx-home/cx-platform-store/issues/197 S0 (DESIGN-197): the row's own split.
// CX_S186_BUILD=parse|datanode|node — how a page's records are built: cx.parse of a text a record
// (the default, as before), cx.parse_data_node of the same text, or the nodes built directly
// (no text parse). Each round prints, and appends to the file CX_S197_OUT names:
//   APPEND-SPLIT-197 <n> records build=<mode> round <r>: build / append-all / close, each with
//   its ms, ns a record and bytes a record on the appending thread; the resident size before
//   the first record, after the close and the process's peak; the collector's heap and cycles.
// CX_S197_TRACE=1 adds the resident size at every 64th page (with the background seals so
// far) and at each background seal's start and end (APPEND-SEAL-197, read on the page after);
// the collector's marked bytes and goal after its last cycle come from VGC_GCTRACE=1;
// CX_S197_NOSEAL=1 raises the run seal bound so no run seal comes due (the log's own
// rotation at cxstore pack_active_seal_bytes, a const, still seals).
// CX_S197_SPAN=1 (https://github.com/cx-home/v/issues/125) reads the row over the span the
// reference (py125b.py) is read over: one round alone, then the reopen and the count of its
// records, then APPEND-SPAN-197 with the process's peak after them, and the process exits — no
// second answer, round or test raises the peak.
// Before each page the row calls the core's dead-stack scrub, from the caller's side, as the
// evaluator does at the entry of a def a cx program calls once a page
// (https://github.com/cx-home/cx-core-code/issues/469, call_scrub_point); its time is in the
// span's. CX_S197_SCRUB=0 reads the row without it (the control arm on one binary).
// CX_S197_PHASES=1 runs test_the_append_phases_197 (one page of 1,000 row events through
// jrn_run_all_payloads, jrn_run_page and jrn_run_page_entries called directly, and the two
// SHA-256 a record alone).

// s197_res — the process's resident size now and its peak, in bytes (0 where unread)
fn s197_res() (i64, i64) {
	$if macos {
		mut info := C.mach_task_basic_info{}
		mut count := u32(C.MACH_TASK_BASIC_INFO_COUNT)
		if C.task_info(C.mach_task_self(), C.MACH_TASK_BASIC_INFO, voidptr(&info), &count) != 0 {
			return 0, 0
		}
		return i64(info.resident_size), i64(info.resident_size_max)
	} $else {
		return 0, 0
	}
}

// s197_jobs — the background seal jobs in flight now (one a store at most)
fn s197_jobs() int {
	mut l := unsafe { g_jrun_bg_lock }
	l.@lock()
	k := g_jrun_bg_jobs.len
	l.unlock()
	return k
}

fn s197_out(line string) {
	println(line)
	p := os.getenv('CX_S197_OUT')
	if p != '' {
		mut f := os.open_append(p) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn s197_text(k int) string {
	return '[delta op=:create identity="acct-${k}" [record [id "acct-${k}"] [amount ${(k * 37) % 10000}]]]'
}

// s197_node — record k built as nodes, no text parse: the parsed template's own attributes
// (its op atom as the parser types it) with the identity replaced, the body built by hand
fn s197_node(tp cx.Node, k int, text_id bool) cx.Node {
	id := 'acct-${k}'
	e := tp.element()
	mut a := e.attrs.clone()
	a[1].value = cx.sv_of(id)
	idn := if text_id { cx.mk_text(id) } else { cx.mk_string(id) }
	return cx.mk_element(cx.Element{
		name:  'delta'
		attrs: a
		items: [
			cx.mk_element(cx.Element{
				name:  'record'
				items: [
					cx.mk_element(cx.Element{
						name:  'id'
						items: [idn]
					}),
					cx.mk_element(cx.Element{
						name:  'amount'
						items: [cx.mk_int(i64((k * 37) % 10000))]
					}),
				]
			}),
		]
	})
}

struct S197Mode {
	mode    string
	tp      cx.Node
	text_id bool
}

// s197_mode — the build mode, checked once: the node build and the data-node parse render
// record 1 and record 7777 exactly as the default parse does
fn s197_mode() S197Mode {
	env := os.getenv('CX_S186_BUILD')
	mode := if env == '' { 'parse' } else { env }
	assert mode in ['parse', 'datanode', 'node'], 'CX_S186_BUILD=${mode}: parse, datanode or node'
	tp := (cx.parse(s197_text(1)) or { panic('parse') }).elements[0]
	t7 := (cx.parse(s197_text(7777)) or { panic('parse') }).elements[0]
	want1 := render_canonical(tp)
	want7 := render_canonical(t7)
	mut text_id := false
	if mode == 'node' {
		if render_canonical(s197_node(tp, 1, false)) != want1 {
			text_id = true
		}
		got1 := render_canonical(s197_node(tp, 1, text_id))
		assert got1 == want1, 'node build of record 1: ${got1} against ${want1}'
		assert render_canonical(s197_node(tp, 7777, text_id)) == want7, 'node build of record 7777'
	}
	if mode == 'datanode' {
		d1 := cx.parse_data_node(s197_text(1)) or { panic('parse_data_node') }
		assert render_canonical(d1) == want1, 'data-node parse of record 1: ${render_canonical(d1)} against ${want1}'
	}
	return S197Mode{
		mode:    mode
		tp:      tp
		text_id: text_id
	}
}

fn s197_events(m S197Mode, from int, n int) []cx.Node {
	mut evs := []cx.Node{cap: 1000}
	for k in from .. from + 1000 {
		if k > n {
			break
		}
		if m.mode == 'node' {
			evs << s197_node(m.tp, k, m.text_id)
		} else if m.mode == 'datanode' {
			dn := cx.parse_data_node(s197_text(k)) or { panic('parse_data_node') }
			evs << dn
		} else {
			evs << (cx.parse(s197_text(k)) or { panic('parse') }).elements[0]
		}
	}
	return evs
}

struct S197Split {
mut:
	build_ns u64
	build_b  u64
	app_ns   u64
	app_b    u64
}

fn s186r_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url),
		cx.mk_string('acme')]) or { panic('open ${url}') }
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	return j
}

// s186r_page — one page of the row; `answer` "last" asks journal-append-all for the last entry
// alone (cx-platform-store#197, RULING (DISPATCHER, NO-ASKS-1) 08:56 ET 12-14), else the default
fn s186r_page(j cx.Node, from int, n int, m S197Mode, mut sp S197Split, answer string) {
	a0 := gc_thread_allocated()
	t0 := time.sys_mono_now()
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
	evs := s197_events(m, from, n)
	sq := store_seq(evs)
	t1 := time.sys_mono_now()
	a1 := gc_thread_allocated()
	mut args := [j, sq, at]
	if answer == 'last' {
		args << cx.mk_map([cx.mk_entry('answer', cx.mk_string('last'))])
	}
	r := journal_stdlib_builtin('journal-append-all', args) or {
		panic('append-all ${from}')
	}
	t2 := time.sys_mono_now()
	a2 := gc_thread_allocated()
	sp.build_ns += t1 - t0
	sp.build_b += a1 - a0
	sp.app_ns += t2 - t1
	sp.app_b += a2 - a1
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
	want := if answer == 'last' { 1 } else { evs.len }
	assert store_seq_items(r).len == want
}

fn s186r_sid(j cx.Node) int {
	jj, _, _ := jrn_get_open(j)
	return jj.store_id
}

// s186r_erase_n — n addresses erased in the directory (none in the log), as an erasure leaves
// them: the address, its filter key, where it stands in the default stream
fn s186r_erase_n(j cx.Node, n int) {
	mut dir := jrn_run_dir(s186r_sid(j), true)
	skey := jrn_run_key('acme', '')
	dir.mu.lock()
	for i in 0 .. n {
		a := '${cx.cx_default_hash_algo}:${sha256.hexhash('s186r-${i}')}'
		dir.erased_put(a)
		dir.erased_at[jrun_erase_key(a, skey)] = 1
	}
	dir.mu.unlock()
	g_jrun_erased_n += u64(n)
}

struct S186Row {
	ms    f64
	seals u64
	work  f64
	b     u64
}

fn s186r_round(root string, n int, e int, r int, m S197Mode, answer string) S186Row {
	name := 's${n}e${e}r${r}${answer}'
	url := 'file://${root}/${name}'
	j := s186r_open(url)
	if e > 0 {
		s186r_erase_n(j, e)
	}
	trace := os.getenv('CX_S197_TRACE') != ''
	mut sp := S197Split{}
	scrub := os.getenv('CX_S197_SCRUB') != '0'
	mut scrub_ns := u64(0)
	res0, _ := s197_res()
	c0 := gc_cycles()
	s0, w0 := g_jrun_bg_seals, g_jrun_bg_work_ns
	// cx-platform-store#197 P5: the seals on the appending thread and in the background, each
	// with its time and the log record bytes it took
	fs0, fns0, fraw0, braw0 := g_jrun_seals, g_jrun_seal_ns, g_jrun_seal_raw, g_jrun_bg_raw
	// cx-platform-store#224 S2: the seals past the steady cap (the worker behind) and the runs the
	// background seals made
	st0, rn0, pj0 := g_jrun_steady_seals, g_jrun_bg_runs, g_jrun_pool_jobs
	// cx-platform-store#226: the file cap's counts (READ)
	cs0 := g_jrun_cap_seals
	cj0 := g_jrun_cap_ckpt_joins
	ce0, ch0 := g_jrun_cap_eager_jobs, g_jrun_cap_hard_seals
	jrun_226_ph_reset()
	g_jrun_cap_rest_max = 0
	g_jrun_cap_over_ns_max = 0
	cxstore.pack_active_226_reset()
	// cx-platform-store#224 S2 (DESIGN-224 re-plan (b')): the most unsealed run bytes the log held,
	// read after each page (a READ: where the pool's bound sits against this row)
	mut backlog := i64(0)
	rms := store_lookup(s186r_sid(j)) or { panic('store') }
	a0 := gc_thread_allocated()
	t0 := time.sys_mono_now()
	mut i := 1
	mut pg := 0
	// CX_S197_FLOOR_CAP_MB (test-only row switch, DESIGN-197 S1 / https://github.com/cx-home/v/issues/125):
	// the floor's heap cap set to this many MB after the first page (the store puts 7 MB there)
	floor_cap_mb := os.getenv('CX_S197_FLOOR_CAP_MB').int()
	mut jobs_seen := s197_jobs()
	mut seals_seen := g_jrun_bg_seals
	// cx-platform-store#224 S15 bar L (DESIGN-224 rev 5, design-store224e 15:00 ET 12-20): in the
	// CX_S224_LIVE=1 child, the FLOOR of the live heap over the last 1,000,000 records of the row —
	// at every 100,000th record a full collection, then heap_size - free_bytes (the read
	// APPEND-LIVE-224 takes before the close), the least of the 10 kept. The floor is the live heap
	// at a moment no seal job's blobs are pending: a finished pool job's blobs (about 1.2 MB) stay
	// live until the next flush installs them, so ONE read before the close moves 1.47-3.01 MB with
	// the job in flight (design-store226c, box-p STREAMS-box-p/state/measure/ds226c/p2/log) and is not
	// a read of growth. The collector's own marked figure (vgc_closure_marked) is not used: it did
	// not count the planted buffers (4 MB planted moved its least by 0.8 MB, box-2 15:15 ET 12-20).
	// CX_S224_PLANT=1 (test-only, bar L's red): a 2 MB buffer held a 1,000,000 records.
	floor_on := os.getenv('CX_S224_LIVE') == '1'
	// S15 rev 2: the window is the last 4,000,000 records (never the first 1,000,000): the live heap is a
	// saw on the active log's rotations (about one a 3.7 M records: 2.40 MB at 12 M, 1.64 at 13 M, 1.62 at
	// 16 M, quiet box-p STREAMS-box-p/state/measure/ds224e/s17/log), and a 1,000,000 window at 12 M sat on
	// one tooth. The window now holds a whole rotation.
	floor_from := if n > 5000000 { n - 4000000 } else if n > 1000000 { 1000000 } else { 0 }
	mut floor_b := i64(0)
	mut floor_k := 0
	plant_on := os.getenv('CX_S224_PLANT') == '1'
	mut plant := [][]u8{}
	for i <= n {
		if scrub {
			ts0 := time.sys_mono_now()
			C.cx_stack_scrub_kept(s186r_scrub_bytes)
			scrub_ns += time.sys_mono_now() - ts0
		}
		s186r_page(j, i, n, m, mut sp, answer)
		if rms.obj_pack != unsafe { nil } {
			lb := rms.obj_pack.run_log_bytes()
			if lb > backlog {
				backlog = lb
			}
		}
		if pg == 0 && floor_cap_mb > 0 {
			gc_set_headroom_floor_cap_mb(floor_cap_mb)
		}
		if plant_on && (i + 999) % 1000000 == 0 {
			plant << []u8{len: 2 * 1048576, init: u8(index | 1)}
		}
		if floor_on && i > floor_from && (i + 999) % 100000 == 0 {
			gc_collect()
			fhu := gc_heap_usage()
			fl := i64(fhu.heap_size) - i64(fhu.free_bytes)
			if floor_k == 0 || fl < floor_b {
				floor_b = fl
			}
			floor_k++
		}
		i += 1000
		pg++
		if trace {
			// a background seal's start (a job installed) and end (adopted: g_jrun_bg_seals
			// moves), read a page after it: the resident size then
			jobs_now := s197_jobs()
			seals_at := g_jrun_bg_seals
			if jobs_now != jobs_seen || seals_at != seals_seen {
				now, pk := s197_res()
				now_mb := f64(now) / 1048576.0
				pk_mb := f64(pk) / 1048576.0
				what := if jobs_now > jobs_seen { 'start' } else { 'end' }
				s197_out('APPEND-SEAL-197 ${n} records build=${m.mode} round ${r} page ${pg}: seal ${what}, jobs ${jobs_now}, ${seals_at - s0} background seals, resident ${now_mb:.2f} MB, peak ${pk_mb:.2f} MB, heap ${gc_heap_usage().heap_size} B')
				jobs_seen = jobs_now
				seals_seen = seals_at
			}
		}
		if trace && pg % 64 == 0 {
			now, pk := s197_res()
			now_mb := f64(now) / 1048576.0
			pk_mb := f64(pk) / 1048576.0
			seals_now := g_jrun_bg_seals - s0
			heap_now := gc_heap_usage().heap_size
			cyc_now := gc_cycles() - c0
			s197_out('APPEND-TRACE-197 ${n} records build=${m.mode} round ${r} page ${pg}: resident ${now_mb:.2f} MB, peak ${pk_mb:.2f} MB, ${seals_now} background seals, heap ${heap_now} B, ${cyc_now} collections')
		}
	}
	// cx-platform-store#224 S12 bar L (design-store224c 09:25 ET 12-20): CX_S224_LIVE=1 — a
	// child of its own (the collect moves its time and peak): the live heap after the append,
	// before the close, as a full collection leaves it (heap_size - free_bytes)
	if os.getenv('CX_S224_LIVE') == '1' {
		gc_collect()
		lhu := gc_heap_usage()
		live_b := i64(lhu.heap_size) - i64(lhu.free_bytes)
		s197_out('APPEND-LIVE-224 ${n} records round ${r}: live ${live_b} B (${f64(live_b) / 1048576.0:.2f} MB) after a collection before the close; heap ${lhu.heap_size} B free ${lhu.free_bytes} B')
		mut plant_b := 0
		for b in plant {
			plant_b += b.len
		}
		s197_out('APPEND-FLOOR-224 ${n} records round ${r}: floor ${floor_b} B (${f64(floor_b) / 1048576.0:.2f} MB), the least live of ${floor_k} collections over the last 4,000,000 records (never the first 1,000,000); planted ${plant_b} B')
	}
	tc0 := time.sys_mono_now()
	ac0 := gc_thread_allocated()
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	t1 := time.sys_mono_now()
	ac1 := gc_thread_allocated()
	res1, peak := s197_res()
	hu := gc_heap_usage()
	nf := f64(n)
	close_ns := t1 - tc0
	b_ms := f64(sp.build_ns) / 1e6
	b_ns := f64(sp.build_ns) / nf
	b_b := f64(sp.build_b) / nf
	a_ms := f64(sp.app_ns) / 1e6
	a_ns := f64(sp.app_ns) / nf
	a_b := f64(sp.app_b) / nf
	c_ms := f64(close_ns) / 1e6
	c_ns := f64(close_ns) / nf
	c_b := ac1 - ac0
	ac_ms := f64(sp.app_ns + close_ns) / 1e6
	ac_ns := f64(sp.app_ns + close_ns) / nf
	r0_mb := f64(res0) / 1048576.0
	r1_mb := f64(res1) / 1048576.0
	pk_mb := f64(peak) / 1048576.0
	mem_use := gc_memory_use()
	cyc := gc_cycles() - c0
	bg := g_jrun_bg_seals - s0
	fg_n := g_jrun_seals - fs0
	fg_ms := f64(g_jrun_seal_ns - fns0) / 1e6
	fg_mb := f64(g_jrun_seal_raw - fraw0) / 1048576.0
	bg_ms := f64(g_jrun_bg_work_ns - w0) / 1e6
	bg_mb := f64(g_jrun_bg_raw - braw0) / 1048576.0
	fg_rate := if fg_mb > 0 { fg_ms / fg_mb } else { 0.0 }
	bg_rate := if bg_mb > 0 { bg_ms / bg_mb } else { 0.0 }
	s197_out('APPEND-SEALS-197 ${n} records round ${r}: appending thread ${fg_n} seals ${fg_ms:.1f} ms ${fg_mb:.2f} MB (${fg_rate:.2f} ms a MB); background ${bg} seals ${bg_ms:.1f} ms ${bg_mb:.2f} MB (${bg_rate:.2f} ms a MB)')
	st_n := g_jrun_steady_seals - st0
	rot_n, lf_max, thr_b := cxstore.pack_active_226_counts()
	act_b := os.file_size(os.join_path(root, name, '.cxpack-active'))
	oc_ms := f64(g_jrun_cap_over_ns_max) / 1000000.0
	bg_runs := g_jrun_bg_runs - rn0
	pool_jobs := g_jrun_pool_jobs - pj0
	s197_out('APPEND-SEALS-224 ${n} records round ${r}: steady seals ${st_n} (on the appending thread past jrun_steady_max); background ${bg} seals ${bg_rate:.2f} ms a MB, ${bg_runs} runs (${f64(bg_runs) / f64(if bg > 0 { bg } else { 1 }):.2f} a seal), pool ${jrun_pool_width()}; pool jobs ${pool_jobs} (past ${f64(jrun_pool_at()) / 1048576.0:.1f} MB); max backlog ${f64(backlog) / 1048576.0:.2f} MB; cap seals ${g_jrun_cap_seals - cs0}, log file max ${lf_max} B, rotations ${rot_n}, through blob MB ${f64(thr_b) / 1048576.0:.2f}, .cxpack-active after close ${act_b} B, cap ckpt joins ${g_jrun_cap_ckpt_joins - cj0}, cap eager jobs ${g_jrun_cap_eager_jobs - ce0}, cap seal rest max ${g_jrun_cap_rest_max} B, cap hard seals ${g_jrun_cap_hard_seals - ch0}, over-cap ms max ${oc_ms:.1f}; cap rotation phases ${jrun_226_ph_line()}')
	s197_out('APPEND-SPLIT-197 ${n} records ${e} erased build=${m.mode} answer=${answer} round ${r}: build ${b_ms:.1f} ms ${b_ns:.0f} ns ${b_b:.0f} B a record; append-all ${a_ms:.1f} ms ${a_ns:.0f} ns ${a_b:.0f} B a record; close ${c_ms:.1f} ms ${c_ns:.0f} ns a record ${c_b} B; append-all + close ${ac_ms:.1f} ms ${ac_ns:.0f} ns a record; resident before ${r0_mb:.2f} MB after ${r1_mb:.2f} MB process peak ${pk_mb:.2f} MB; heap ${hu.heap_size} B free ${hu.free_bytes} B unmapped ${hu.unmapped_bytes} B memory_use ${mem_use} B; ${cyc} collections; ${bg} background seals')
	out := S186Row{
		ms:    f64(t1 - t0) / 1e6
		seals: g_jrun_bg_seals - s0
		work:  f64(g_jrun_bg_work_ns - w0) / 1e6
		b:     gc_thread_allocated() - a0
	}
	if e > 0 {
		g_jrun_erased_n -= u64(e)
	}
	// every record reads back after a reopen (the erased addresses were never written down)
	tr0 := time.sys_mono_now()
	j2 := s186r_open(url)
	jj, _, _ := jrn_get_open(j2)
	_, last := jrn_run_span(jj.store_id, 'acme', '')
	assert last == n, 'reopened: ${last} of ${n} records'
	_ := journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	tr1 := time.sys_mono_now()
	os.rmdir_all(os.join_path(root, name)) or {}
	if os.getenv('CX_S197_SPAN') != '' {
		_, span_pk := s197_res()
		whole_ms := f64(sp.build_ns + sp.app_ns + close_ns + scrub_ns) / 1e6
		scrub_ms := f64(scrub_ns) / 1e6
		ro_ms := f64(tr1 - tr0) / 1e6
		span_mb := f64(span_pk) / 1048576.0
		s197_out('APPEND-SPAN-197 ${n} records build=${m.mode} answer=${answer} scrub=${scrub}: build + append-all + close ${whole_ms:.1f} ms (build ${b_ms:.1f}, append-all ${a_ms:.1f}, close ${c_ms:.1f}, scrub ${scrub_ms:.2f} ms); reopen + count + close ${ro_ms:.1f} ms; counted ${last}; process peak at the append\'s close ${pk_mb:.2f} MB, after the reopen and count ${span_mb:.2f} MB (${span_pk} B); ${gc_cycles() - c0} collections')
		os.rmdir_all(root) or {}
		exit(0)
	}
	return out
}

fn s186r_mid_f(xs []f64) f64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn s186r_mid_u(xs []u64) u64 {
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn test_the_background_seal_row_none_and_64000_erased_186() {
	root := os.join_path(os.temp_dir(), 'cx_s186r_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	env := os.getenv('CX_S186_ROWS')
	sizes := if env != '' { env.split(',').map(it.int()) } else { [12000] }
	eenv := os.getenv('CX_S186_ERASED')
	erased := if eenv != '' { eenv.split(',').map(it.int()) } else { [0, 64000] }
	nr := if os.getenv('CX_S186_ROUNDS') != '' { os.getenv('CX_S186_ROUNDS').int() } else { 3 }
	m := s197_mode()
	// https://github.com/cx-home/cx-platform-store/issues/224: the row as the product runs it (the CLI turns
	// the effect trace off, cx-private#1978); test_the_append_growth_224 sets it in its children
	if os.getenv('CX_S224_EFFECTS_OFF') == '1' {
		effects_trace_disable()
	}
	saved_seal := g_jrun_seal_bytes
	if os.getenv('CX_S197_NOSEAL') != '' {
		g_jrun_seal_bytes = i64(1) << 40
	}
	defer {
		g_jrun_seal_bytes = saved_seal
	}
	// cx-platform-store#197: both answers, interleaved in each round (CX_S197_ANSWER: a list of
	// "all" (the default answer) and "last" (answer: "last"); both unless named)
	aenv := os.getenv('CX_S197_ANSWER')
	answers := if aenv != '' { aenv.split(',') } else { ['all', 'last'] }
	for a in answers {
		assert a in ['all', 'last'], 'CX_S197_ANSWER=${aenv}: all, last'
	}
	for n in sizes {
		for e in erased {
			mut rs := [][]S186Row{len: answers.len}
			for r in 0 .. nr {
				for k, a in answers {
					rs[k] << s186r_round(root, n, e, r, m, a)
				}
			}
			for k, a in answers {
				ms := s186r_mid_f(rs[k].map(it.ms))
				seals := s186r_mid_u(rs[k].map(it.seals))
				work := s186r_mid_f(rs[k].map(it.work))
				b := s186r_mid_u(rs[k].map(it.b))
				rounds := rs[k].map('${it.ms:.1f} ms ${it.seals} seals ${it.work:.1f} ms ${it.b} B').join(' / ')
				println('SEAL-BG-ROW-186 ${n} records ${e} erased answer=${a}: ${ms:.1f} ms appends + close, ${seals} background seals, ${work:.1f} ms in their workers, ${b} B on the appending thread (middle of ${nr}; rounds ${rounds})')
			}
		}
	}
}

// test_the_append_holds_the_collector_floor_125 — https://github.com/cx-home/v/issues/125 S1b-S
// (DESIGN-125 (26)): a journal's run append holds the collector's headroom floor (6 MB) from its
// first page to the store's last close: 96,000 records collect at most once per 4 MB the appending
// thread allocated (the adaptive ~2 MB headroom collects about once per 2 MB: -prod 102 times at
// 96,000, debug 297; a 6 MB pin -prod 32, box-p p4j-t1 / p4j-b7). A bound per MB holds in the debug
// build the store row runs and in -prod alike. The floor goes back at the close. Not read under an
// operator's VGC_NEXT_GC_MB / VGC_GC_PERCENT (the store sets no floor).
fn test_the_append_holds_the_collector_floor_125() {
	$if vgc ? {
		if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
			return
		}
		root := os.join_path(os.temp_dir(), 'cx_s125f_${os.getpid()}')
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or { panic(err) }
		defer {
			os.rmdir_all(root) or {}
		}
		floor0 := gc_headroom_floor_mb()
		cap0 := gc_headroom_floor_cap_mb()
		m := s197_mode()
		c0 := gc_cycles()
		a0 := gc_thread_allocated()
		row := s186r_round(root, 96000, 0, 0, m, 'all')
		cyc := gc_cycles() - c0
		mb := f64(gc_thread_allocated() - a0) / 1048576.0
		println('FLOOR-125 96000 records: ${cyc} collections over ${mb:.1f} MB allocated (one per ${mb / f64(if cyc > 0 { cyc } else { 1 }):.2f} MB), ${row.ms:.1f} ms; floor before ${floor0} MB, after the close ${gc_headroom_floor_mb()} MB')
		assert f64(cyc) * 4.0 <= mb, '96,000 appended records collected ${cyc} times over ${mb:.1f} MB (want at most one per 4 MB: the append holds a 6 MB headroom floor)'
		assert gc_headroom_floor_mb() == floor0, 'the floor stayed at ${gc_headroom_floor_mb()} MB after the store closed (was ${floor0})'
		// S1c-S: and the floor's heap cap (7 MB) goes back with it
		assert gc_headroom_floor_cap_mb() == cap0, 'the floor cap stayed at ${gc_headroom_floor_cap_mb()} MB after the store closed (was ${cap0})'
	}
}

// test_an_empty_append_holds_no_floor_125 — https://github.com/cx-home/v/issues/125 S1c-S
// (DESIGN-125 (27)): an append-all of no events on the run lane appends nothing, so it starts no
// append session: the collector's headroom floor stays as found while the store is open (store
// 212's no-append arm read +2.25 MB from a floor an empty batch put). Not read under an
// operator's VGC_NEXT_GC_MB / VGC_GC_PERCENT (the store sets no floor).
fn test_an_empty_append_holds_no_floor_125() {
	$if vgc ? {
		if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
			return
		}
		root := os.join_path(os.temp_dir(), 'cx_s125e_${os.getpid()}')
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or { panic(err) }
		defer {
			os.rmdir_all(root) or {}
		}
		floor0 := gc_headroom_floor_mb()
		j := s186r_open('file://${root}/empty')
		at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
			cx.mk_entry('authority', cx.mk_string('g')), cx.mk_entry('durability', cx.mk_string('none'))])
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq([]cx.Node{}), at]) or {
			panic('append-all of no events')
		}
		held := gc_headroom_floor_mb()
		_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		println('FLOOR-125 empty append-all: floor before ${floor0} MB, open after the batch ${held} MB, after the close ${gc_headroom_floor_mb()} MB')
		assert !is_err_value(r), 'append-all of no events: ${render_canonical(r)}'
		assert store_seq_items(r).len == 0
		assert held == floor0, 'an append-all of no events put the floor at ${held} MB (was ${floor0}): it appended nothing'
		assert gc_headroom_floor_mb() == floor0
	}
}

// test_a_big_live_append_holds_no_trigger_125 — https://github.com/cx-home/v/issues/125 S1c-S
// second cut (design-v125l 03:14 ET 12-19): the first page's trigger hold (gc_hold_trigger_mb(6))
// obeys the floor's 7 MB heap cap as the floor does: over about 15 MB live the hold is given back
// at once, so the trigger stays where the pacer had it (store 212's appends read 1.20 MB against
// 0.22 with the hold kept, box-p p4k-t1/t2). Read by a probe right after the page: a 5 MB hold of
// our own is refused (held 0) while the store's 6 MB one is still in place, taken once it is gone.
// No collection may run between the page and the probe (the 15 MB are collected first).
// Not read under an operator's VGC_NEXT_GC_MB / VGC_GC_PERCENT (the store sets no floor).
fn test_a_big_live_append_holds_no_trigger_125() {
	$if vgc ? {
		if os.getenv('VGC_NEXT_GC_MB') != '' || os.getenv('VGC_GC_PERCENT') != '' {
			return
		}
		root := os.join_path(os.temp_dir(), 'cx_s125b_${os.getpid()}')
		os.rmdir_all(root) or {}
		os.mkdir_all(root) or { panic(err) }
		defer {
			os.rmdir_all(root) or {}
		}
		mut keep := [][]u8{}
		for _ in 0 .. 15 {
			keep << []u8{len: 1048576, init: 1}
		}
		m := s197_mode()
		mut sp := S197Split{}
		j := s186r_open('file://${root}/big')
		gc_collect()
		c0 := gc_cycles()
		// the pacer's own trigger is under live + 5 MB, else the probe could not tell the hold
		pre := gc_hold_trigger_mb(5)
		gc_release_trigger(pre)
		assert pre.held != 0, 'the pacer\'s trigger is already 5 MB over ${pre.live / 1048576} MB live: the probe cannot read the hold'
		s186r_page(j, 0, 10, m, mut sp, 'all')
		probe := gc_hold_trigger_mb(5)
		ran := gc_cycles() - c0
		gc_release_trigger(probe)
		_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		println('HOLD-125 15 MB live, first page of 10: live before the page ${pre.live / 1048576} MB, probe 5 MB hold after it held=${probe.held} live=${probe.live}, ${ran} collections between; kept ${keep.len} x ${keep[14].len} B')
		assert ran == 0, 'a collection ran between the page and the probe: the read is void'
		assert pre.live > 7 * 1048576, 'live ${pre.live} B is under the 7 MB cap: the case proves nothing'
		assert probe.held != 0, 'the first page over ${pre.live / 1048576} MB live left the trigger held 6 MB over it (the hold must obey the 7 MB cap)'
	}
}

// test_the_append_phases_197 — CX_S197_PHASES=1 (a read, not asserted beyond its own sanity):
// CX_S197_PAGES pages (default 200) of 1,000 row events, each put through the three phases of
// journal-append-all by direct call, then through the whole call; the two SHA-256 a record
// alone (2 blocks for the payload's text, 4 for the entry's canonical text).
fn test_the_append_phases_197() {
	if os.getenv('CX_S197_PHASES') == '' {
		return
	}
	root := os.join_path(os.temp_dir(), 'cx_s197p_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	m := s197_mode()
	pages := if os.getenv('CX_S197_PAGES') != '' { os.getenv('CX_S197_PAGES').int() } else { 200 }
	j := s186r_open('file://${root}/p')
	mut jj, _, _ := jrn_get_open(j)
	msh := store_lookup(jj.store_id) or { panic('store') }
	opts := cx.mk_element(cx.Element{
		name: 'map'
	})
	mut ns := []u64{len: 5}
	mut bs := []u64{len: 5}
	mut sp := S197Split{}
	mut sink := 0
	for p in 0 .. pages {
		from := p * 1000 + 1
		evs := s197_events(m, from, pages * 1000)
		// (0) the items: a seq and a ts a record
		mut a := gc_thread_allocated()
		mut t := time.sys_mono_now()
		items := jrn_all_items(opts, from - 1, evs.len)
		ns[0] += time.sys_mono_now() - t
		bs[0] += gc_thread_allocated() - a
		// (1) the payloads' canonical text and address
		a = gc_thread_allocated()
		t = time.sys_mono_now()
		pays := jrn_run_all_payloads(mut jj, msh, '', evs)
		ns[1] += time.sys_mono_now() - t
		bs[1] += gc_thread_allocated() - a
		assert pays.len == evs.len, 'the lane did not take the page (${pays.len} of ${evs.len})'
		// (2) the page's chain hashes and its run record
		cur := pays[0].addr
		a = gc_thread_allocated()
		t = time.sys_mono_now()
		pg := jrn_run_page(jj.hash_algo, jj.tenant, '', 'u', 'g', cur, items, pays, true) or {
			panic('the page writer did not take the page')
		}
		ns[2] += time.sys_mono_now() - t
		bs[2] += gc_thread_allocated() - a
		assert pg.hashes.len == evs.len
		// (3) the answered entries
		a = gc_thread_allocated()
		t = time.sys_mono_now()
		ents := jrn_run_page_entries(jj.tenant, '', 'u', 'g', cur, items, pg.hashes, pays, evs)
		ns[3] += time.sys_mono_now() - t
		bs[3] += gc_thread_allocated() - a
		sink += ents.len
		// (4) the whole call, the same events
		s186r_page(j, from, pages * 1000, m, mut sp, 'all')
	}
	// the two SHA-256 a record alone
	buf := []u8{len: 384, init: u8(index)}
	mut st := [u32(0x6A09E667), 0xBB67AE85, 0x3C6EF372, 0xA54FF53A, 0x510E527F, 0x9B05688C,
		0x1F83D9AB, 0x5BE0CD19]!
	recs := pages * 1000
	th := time.sys_mono_now()
	for _ in 0 .. recs {
		unsafe {
			jrn_sha256_blocks(&st[0], &buf[0], usize(2))
			jrn_sha256_blocks(&st[0], &buf[128], usize(4))
		}
	}
	sha_ns := time.sys_mono_now() - th
	sink += int(st[0] & 1)
	_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	nf := f64(recs)
	sum_ns := ns[0] + ns[1] + ns[2] + ns[3]
	sum_b := bs[0] + bs[1] + bs[2] + bs[3]
	p0n := f64(ns[0]) / nf
	p0b := f64(bs[0]) / nf
	p1n := f64(ns[1]) / nf
	p1b := f64(bs[1]) / nf
	p2n := f64(ns[2]) / nf
	p2b := f64(bs[2]) / nf
	p3n := f64(ns[3]) / nf
	p3b := f64(bs[3]) / nf
	sn := f64(sum_ns) / nf
	sb := f64(sum_b) / nf
	wn := f64(sp.app_ns) / nf
	wb := f64(sp.app_b) / nf
	rn := wn - sn
	rb := wb - sb
	shn := f64(sha_ns) / nf
	cyc := gc_cycles()
	s197_out('APPEND-PHASES-197 ${recs} records build=${m.mode} (ns / B a record): items+ts ${p0n:.0f} / ${p0b:.0f}; payloads ${p1n:.0f} / ${p1b:.0f}; page hashes+record ${p2n:.0f} / ${p2b:.0f}; answered entries ${p3n:.0f} / ${p3b:.0f}; the four ${sn:.0f} / ${sb:.0f}; the whole call ${wn:.0f} / ${wb:.0f}; remainder (flush, stage, refusals) ${rn:.0f} / ${rb:.0f}; SHA-256 alone, 6 blocks a record ${shn:.0f} ns; ${cyc} collections in the process (sink ${sink})')
}

fn s197_dir_bytes(d string) u64 {
	mut n := u64(0)
	for f in os.ls(d) or { []string{} } {
		fp := os.join_path(d, f)
		if os.is_dir(fp) {
			n += s197_dir_bytes(fp)
		} else if os.is_file(fp) {
			n += os.file_size(fp)
		}
	}
	return n
}

fn s197_mid(xs []u64) u64 {
	if xs.len == 0 {
		return 0
	}
	mut s := xs.clone()
	s.sort()
	return s[s.len / 2]
}

fn s197_max(xs []u64) u64 {
	mut m := u64(0)
	for x in xs {
		if x > m {
			m = x
		}
	}
	return m
}

// test_the_drain_row_197 — CX_S197_DRAIN=1 (cx-platform-store#197 P5 rule 6.3, design-store216d
// 09:35 ET 12-17): a burst of CX_S186_ROWS records (the row's pages) closes with its rest left
// in the log; the store opens again under `durability: background` and takes one cheap read
// (journal-head) every 10 ms until no run is unsealed. Prints the time to that, the jobs, the
// worker's time, the peak resident, the adopting reads' p50 / max against the reads with
// nothing to adopt, and the directory's bytes once closed against the same burst sealed the
// old way (CX_STORE_197_P5 off, closed, reopened and closed).
fn test_the_drain_row_197() {
	if os.getenv('CX_S197_DRAIN') == '' {
		return
	}
	n := if os.getenv('CX_S186_ROWS') != '' { os.getenv('CX_S186_ROWS').int() } else { 768000 }
	root := os.join_path(os.temp_dir(), 'cx_s197d_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrun_197_p5 = -1
		g_jrn_run_lane = false
		os.rmdir_all(root) or {}
	}
	m := s197_mode()
	mut dirs := []u64{}
	for on in [true, false] {
		g_jrun_197_p5 = if on { i8(1) } else { i8(0) }
		url := 'file://${root}/d${on}'
		j := s186r_open(url)
		mut sp := S197Split{}
		mut i := 1
		for i <= n {
			s186r_page(j, i, n, m, mut sp, 'all') // the row's pages: records i .. i + 999, at most n
			i += 1000
		}
		_ := journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		time.sleep(200 * time.millisecond) // a job the close let go ends
		left := s197_dir_bytes(os.join_path(root, 'd${on}'))
		// the open under background, a read every 10 ms
		caps_set_all()
		g_jrn_run_lane = true
		opts := cx.mk_map([cx.mk_entry('durability', cx.mk_string('background'))])
		t0 := time.sys_mono_now()
		j2 := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme'), opts]) or {
			panic('open')
		}
		jj, _, _ := jrn_get_open(j2)
		ms := store_lookup(jj.store_id) or { panic('store') }
		open_ms := f64(time.sys_mono_now() - t0) / 1e6
		unsealed0 := ms.obj_pack.run_live_bytes()
		bg0, w0, ad0 := g_jrun_bg_seals, g_jrun_bg_work_ns, g_jrun_op_adopts
		mut adopting := []u64{}
		mut plain := []u64{}
		mut reads := 0
		for reads < 100000 {
			if !store_jrun_holding(ms) && jrun_bg_get(ms) == unsafe { nil } {
				break
			}
			if !on && reads >= 50 {
				break // the old way: no drain at an open; 50 plain reads for the comparison
			}
			a := g_jrun_op_adopts
			r0 := time.sys_mono_now()
			_ := journal_stdlib_builtin('journal-head', [j2]) or { cx.mk_null() }
			d := time.sys_mono_now() - r0
			if g_jrun_op_adopts > a {
				adopting << d
			} else {
				plain << d
			}
			reads++
			time.sleep(10 * time.millisecond)
		}
		drain_ms := f64(time.sys_mono_now() - t0) / 1e6
		_, pk := s197_res()
		_ := journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
		db := s197_dir_bytes(os.join_path(root, 'd${on}'))
		dirs << db
		how := if on { 'drained' } else { 'stopped' }
		wk := f64(g_jrun_bg_work_ns - w0) / 1e6
		a50 := f64(s197_mid(adopting)) / 1e3
		amx := f64(s197_max(adopting)) / 1e3
		p50 := f64(s197_mid(plain)) / 1e3
		pmx := f64(s197_max(plain)) / 1e3
		pkm := f64(pk) / 1048576.0
		s197_out('APPEND-DRAIN-197 ${n} records P5 ${on}: the burst left ${left} B (${unsealed0} B of runs unsealed); open ${open_ms:.1f} ms; ${how} at ${drain_ms:.0f} ms after ${reads} reads, ${g_jrun_bg_seals - bg0} jobs adopted (${g_jrun_op_adopts - ad0} by a read), worker ${wk:.1f} ms; adopting reads ${adopting.len}: p50 ${a50:.1f} us max ${amx:.1f} us; plain reads ${plain.len}: p50 ${p50:.1f} us max ${pmx:.1f} us; process peak ${pkm:.2f} MB; directory at the close ${db} B')
	}
	pct := f64(dirs[0]) / f64(dirs[1]) * 100.0 - 100.0
	s197_out('APPEND-DRAIN-197 ${n} records: directory drained ${dirs[0]} B, sealed the old way ${dirs[1]} B (${pct:.2f} %)')
}

// test_the_append_limits_197 — https://github.com/cx-home/cx-platform-store/issues/197 FIXED LIMITS
// (RULING APPLES-197B, OPERATOR 17:24 ET 12-19; numbers CONFIRMED by RULING dispatcher 19:18 ET
// 12-19, issuecomment-7877333046), read on the row as shipped (span, answer all, node build) from
// the pin of store 5f69e1aa (box-p box-p-ds197h-l1t, -prod, V 7158b47: 383 ns a record and a peak of
// 17.08 MB at 768,000, 14.41 MB at 12,000):
//   L1 append-all + close <= 420 ns a record at 96,000 and at 768,000 (median of 5);
//   L2 the process peak at the append's close <= 15.2 MB at 12,000 and <= 17.9 MB at 768,000 (max of 3);
//   L3 that peak at 768,000 less the one at 12,000 <= 2.95 MB.
// Each size runs as a child of this binary (the span reads its own process's peak and exits after its
// print: the row test above is this file's first). The numbers are a -prod build's, so the limits are
// read in a -prod build (the close cell's); the debug build the store row runs prints that and returns.
// L1 only with CX_S197_LIMITS_TIMED=1 (a quiet box-p timing cell: a loaded box holds no time bound).
// CX_S197_LIMITS_SCALE=<f> multiplies every limit (0.9 reds each on today's numbers: the red read).
struct S197Lim {
	ns   f64
	peak f64
}

fn s197_lim_run(n int) S197Lim {
	cmd := 'env -u VTEST_ONLY_FN CX_S197_SPAN=1 CX_S197_ANSWER=all CX_S186_BUILD=node CX_S186_ERASED=0 CX_S186_ROUNDS=1 CX_S186_ROWS=${n} CX_S197_TRACE= CX_S197_NOSEAL= CX_S197_SCRUB= CX_S197_FLOOR_CAP_MB= CX_S197_OUT= CX_S197_PHASES= CX_S197_DRAIN= VGC_GCTRACE= VGC_NEXT_GC_MB= VGC_GC_PERCENT= CX_S197_LIMITS_CHILD=1 "${os.executable()}"'
	res := os.execute(cmd)
	assert res.exit_code == 0, 'the ${n}-record child: rc ${res.exit_code}: ${res.output#[-600..]}'
	s224_child_ok(n, res.output)
	mut out := S197Lim{}
	for line in res.output.split_into_lines() {
		if line.starts_with('APPEND-SPLIT-197 ${n} records ') {
			i := line.index('append-all + close ') or { -1 }
			if i >= 0 {
				f := line[i + 'append-all + close '.len..].fields()
				// '<ms> ms <ns> ns a record'
				if f.len >= 3 {
					out = S197Lim{
						...out
						ns: f[2].f64()
					}
				}
			}
		}
		if line.starts_with('APPEND-SPAN-197 ${n} records ') {
			k := "process peak at the append's close "
			i := line.index(k) or { -1 }
			if i >= 0 {
				out = S197Lim{
					...out
					peak: line[i + k.len..].fields()[0].f64()
				}
			}
		}
	}
	assert out.ns > 0 && out.peak > 0, 'the ${n}-record child printed no split or span: ${res.output#[-600..]}'
	return out
}

fn test_the_append_limits_197() {
	if os.getenv('CX_S197_LIMITS_CHILD') != '' || os.getenv('CX_S197_SPAN') != '' {
		return
	}
	pk0, _ := s197_res()
	if pk0 == 0 {
		println('APPEND-LIMITS-197 skipped: no resident read on this platform')
		return
	}
	is_prod := $if prod { true } $else { false }
	if !is_prod {
		println("APPEND-LIMITS-197 not read: the limits are a -prod build's numbers (the close cell builds -prod)")
		return
	}
	sc := if os.getenv('CX_S197_LIMITS_SCALE') != '' {
		os.getenv('CX_S197_LIMITS_SCALE').f64()
	} else {
		1.0
	}
	timed := os.getenv('CX_S197_LIMITS_TIMED') == '1'
	mut peaks := map[int]f64{}
	for n in [12000, 768000] {
		mut mx := 0.0
		for _ in 0 .. 3 {
			r := s197_lim_run(n)
			if r.peak > mx {
				mx = r.peak
			}
		}
		peaks[n] = mx
	}
	growth := peaks[768000] - peaks[12000]
	mut ns := map[int]f64{}
	if timed {
		for n in [96000, 768000] {
			mut xs := []f64{}
			for _ in 0 .. 5 {
				xs << s197_lim_run(n).ns
			}
			ns[n] = s186r_mid_f(xs)
		}
	}
	l2a, l2b, l3, l1 := 15.2 * sc, 17.9 * sc, 2.95 * sc, 420.0 * sc
	tline := if timed {
		'L1 ${ns[96000]:.0f} / ${ns[768000]:.0f} ns a record at 96,000 / 768,000 (<= ${l1:.0f}, median of 5)'
	} else {
		'L1 not read (CX_S197_LIMITS_TIMED unset)'
	}
	println('APPEND-LIMITS-197 scale=${sc}: L2 peak ${peaks[12000]:.2f} MB at 12,000 (<= ${l2a:.2f}), ${peaks[768000]:.2f} MB at 768,000 (<= ${l2b:.2f}) (max of 3); L3 growth ${growth:.2f} MB (<= ${l3:.2f}); ${tline}')
	assert peaks[12000] <= l2a, 'L2: peak ${peaks[12000]:.2f} MB at 12,000 over ${l2a:.2f}'
	assert peaks[768000] <= l2b, 'L2: peak ${peaks[768000]:.2f} MB at 768,000 over ${l2b:.2f}'
	assert growth <= l3, 'L3: growth ${growth:.2f} MB from 12,000 to 768,000 over ${l3:.2f}'
	if timed {
		assert ns[96000] <= l1, 'L1: ${ns[96000]:.0f} ns a record at 96,000 over ${l1:.0f}'
		assert ns[768000] <= l1, 'L1: ${ns[768000]:.0f} ns a record at 768,000 over ${l1:.0f}'
	}
}

// test_no_seal_on_the_appending_thread_224 — https://github.com/cx-home/cx-platform-store/issues/224
// S2 (DESIGN-224, issuecomment-7880541359; re-plan (b') in claims 02:38 ET 12-20):
// cx-platform-store#151 P12's invariant "no seal on the appending thread"
// (journal_run_seal_bg_151_test.v, 12,000 records) read on the row as shipped (span, answer all,
// node build: the #197 row) at 3,000,000 and 12,000,000 records: past jrun_steady_max() bytes of
// unsealed runs the appending thread seals them itself (g_jrun_steady_seals; 1 and 4 on store
// fc06a08e, box-p ds197h l2t), so the background seal must keep pace — its pool (past
// jrun_pool_at() of backlog) does. At 768,000 records the worker keeps under that bound: no pool
// job runs there (the #197 limits row stays as it was). Each size runs as a child of this binary
// (the span exits after its print), in a -prod build only (the row's numbers are -prod's; a debug
// build's appends are slower than its worker and read nothing). CX_S224_ROWS=a,b,c changes the
// sizes (the 0-pool-job check is read at 768,000 alone). The background seal's rate is printed:
// <= 3.0 ms a MB is the expected means, not a bar; CX_S224_TIMED=1 (a quiet box) prints it at 12 M
// against 3.00 (main e0028ff6 read 5.17-5.22 on quiet box-p, ps224-p10a cells t1b / t2, 12-20).
fn s224_row(n int) (int, int, f64, string) {
	cmd := 'env -u VTEST_ONLY_FN CX_S197_SPAN=1 CX_S197_ANSWER=all CX_S186_BUILD=node CX_S186_ERASED=0 CX_S186_ROUNDS=1 CX_S186_ROWS=${n} CX_S197_TRACE= CX_S197_NOSEAL= CX_S197_SCRUB= CX_S197_FLOOR_CAP_MB= CX_S197_OUT= CX_S197_PHASES= CX_S197_DRAIN= VGC_GCTRACE= VGC_NEXT_GC_MB= VGC_GC_PERCENT= CX_S197_LIMITS_CHILD=1 "${os.executable()}"'
	res := os.execute(cmd)
	assert res.exit_code == 0, 'the ${n}-record child: rc ${res.exit_code}: ${res.output#[-600..]}'
	s224_child_ok(n, res.output)
	for line in res.output.split_into_lines() {
		if !line.starts_with('APPEND-SEALS-224 ${n} records ') {
			continue
		}
		mut steady := -1
		mut jobs := -1
		mut rate := -1.0
		if i := line.index('steady seals ') {
			steady = line[i + 'steady seals '.len..].fields()[0].int()
		}
		if i := line.index('pool jobs ') {
			jobs = line[i + 'pool jobs '.len..].fields()[0].int()
		}
		if j := line.index('background ') {
			rest := line[j..]
			if m := rest.index(' seals ') {
				rate = rest[m + ' seals '.len..].fields()[0].f64()
			}
		}
		return steady, jobs, rate, line
	}
	assert false, 'the ${n}-record child printed no APPEND-SEALS-224 line: ${res.output#[-600..]}'
	return -1, -1, -1.0, ''
}

fn test_no_seal_on_the_appending_thread_224() {
	if os.getenv('CX_S197_LIMITS_CHILD') != '' || os.getenv('CX_S197_SPAN') != '' {
		return
	}
	is_prod := $if prod { true } $else { false }
	if !is_prod {
		println('APPEND-SEALS-224 not read: the row is a -prod build\'s')
		return
	}
	env := os.getenv('CX_S224_ROWS')
	sizes := if env != '' { env.split(',').map(it.int()) } else { [768000, 3000000, 12000000] }
	for n in sizes {
		steady, jobs, rate, line := s224_row(n)
		println(line)
		println('NO-SEAL-ON-APPEND-224 ${n} records: ${steady} seals on the appending thread past the steady cap (bar 0); ${jobs} pool jobs; background ${rate:.2f} ms a MB')
		assert steady == 0, '${steady} seals ran on the appending thread at ${n} records (the background worker fell behind)'
		if n == 768000 {
			assert jobs == 0, '${jobs} pool jobs at 768,000 records (the worker keeps up there: no helper is made)'
		}
		if n == 12000000 && os.getenv('CX_S224_TIMED') == '1' {
			// a print, not a bar (design-store224d 11:28 ET 12-20, the comment above)
			println('NO-SEAL-ON-APPEND-224 ${n} records: background seal ${rate:.2f} ms a MB (expected means <= 3.00, not a bar)')
		}
	}
}

// test_the_append_growth_224 — https://github.com/cx-home/cx-platform-store/issues/224 (S2/S3: the
// append's memory and time a record keep rising as one stream grows). DESIGN-224 S0
// (issuecomment-7880541359), barred by S12 (DESIGN-224 rev 4, issuecomment-7887583133: path (a) of
// RULING (dispatcher, interim) 08:28 ET 12-20). Read on the row as shipped (span, answer all, node
// build) with the effect trace off as the product runs (cx-private#1978), each size a child of this
// binary as test_the_append_limits_197's, the median of 3 children a size:
//   bar T: append-all + close ns a record at 12,000,000 <= 1.40 x the figure at 768,000 (only with
//          CX_S224_TIMED=1, a quiet box-p timing cell; RULING (OPERATOR) 16:12 ET 12-20 STORE224-TIME
//          (b): 1.10 before it; the release head read 1.27 x, the rise past 12,000,000 has its own
//          issue);
//   bar P: the process peak at the append's close grows <= s224_g_main_mb + 0.5 MB from 3,000,000 to
//          12,000,000 records.
//   bar L: the live heap after the append (APPEND-LIVE-224: a CX_S224_LIVE=1 child of its own runs
//          gc_collect() before the close and reads heap_size - free_bytes) at 12,000,000 records,
//          the median of 3 children, <= the least of 3 children at 3,000,000 + 0.5 MB
//          (design-store224c 11:16 ET 12-20: the 3 M read is bimodal, 1.5-1.7 or 2.4-3.3 MB, the
//          12 M read is tight; on quiet box-p main e0028ff6 held it by 0.30-0.46 MB and the pre-S1
//          tree b3f43547 went over by 0.25 MB, ps224-p10a cell t1b).
//          S13 made that read a print (it moves with the seal job in flight). S15 (DESIGN-224 rev 5):
//          bar L is the FLOOR of the live heap — APPEND-FLOOR-224, the least of 10 collect-and-read
//          samples over the last 1,000,000 records of the live child, the median of 3 children a size —
//          at 12,000,000 <= the same at 3,000,000 + 0.5 MB; CX_S224_PLANT=1 is its red.
// CX_S224_OUT=<file> appends the line there (a passing test prints nothing); CX_S224_EFFECTS=on
// keeps the trace on (the issue's own rows).
//
// s224_g_main_mb — G_main: store main e0028ff6's own median growth of the process peak from
// 3,000,000 to 12,000,000 records, x3 on quiet box-p (one cell, CX_S224_TIMED=1), rounded up to
// 0.1 MB: 4.41 / 4.20 / 4.17 MB, median 4.20 (ps224-p10a, box-p cell box-p-ps224p10a-t1b.sh, 11:09 ET
// 12-20, load 3.5-3.9; binary sha256 16aa2ab1, V 1a018eb4ff, core 63a7210f; raw
// STREAMS-box-p/state/measure/ps224p10a/t1b/). It was +3.95 MB on 9d0db018 (issuecomment-7885834225).
const s224_g_main_mb = 4.2

struct S224Run {
	ns    f64
	peak  f64
	live  f64
	fg    int
	cyc   f64
	floor f64 // S15: the least marked MB over the last 1,000,000 records (the live child)
	fk    int // S15: the cycles that floor was taken over
}

// s224_child_ok — https://github.com/cx-home/cx-platform-store/issues/224 S13 (design-store226c 14:47 ET
// 12-20): a child whose row failed an assert goes on into the file's next test function and
// exits 0, and that function prints lines of the same names for ITS row (96,000 records). On
// main the 12,000,000-record child's reopen failed (CXER1120: a 2.1 GiB active log,
// https://github.com/cx-home/cx-platform-store/issues/226) and every reader here kept the LAST
// line, so the gate read 394 ns a record "at 12,000,000" where the row had printed 490. A reader
// takes the lines of its own n only, and a child that printed a failed assert fails the gate.
fn s224_child_ok(n int, output string) {
	for line in output.split_into_lines() {
		t := line.trim_space()
		failed := t.starts_with('Message:') || t.starts_with('assert ')
			|| t.starts_with('> assert ') || (line.contains('.v:') && line.contains(': fn '))
		assert !failed, 'the ${n}-record child printed a failed assert (its row did not finish; a later row\'s lines are not its figures): ${line}'
	}
}

fn s224_field(line string, k string) f64 {
	i := line.index(k) or { return -1.0 }
	return line[i + k.len..].fields()[0].f64()
}

fn s224_run(n int, live bool) S224Run {
	lv := if live { '1' } else { '' }
	cmd := 'env -u VTEST_ONLY_FN CX_S224_LIVE=${lv} CX_S197_SPAN=1 CX_S197_ANSWER=all CX_S186_BUILD=node CX_S186_ERASED=0 CX_S186_ROUNDS=1 CX_S186_ROWS=${n} CX_S197_TRACE= CX_S197_NOSEAL= CX_S197_SCRUB= CX_S197_FLOOR_CAP_MB= CX_S197_OUT= CX_S197_PHASES= CX_S197_DRAIN= VGC_GCTRACE= VGC_NEXT_GC_MB= VGC_GC_PERCENT= CX_S197_LIMITS_CHILD=1 "${os.executable()}"'
	res := os.execute(cmd)
	assert res.exit_code == 0, 'the ${n}-record child: rc ${res.exit_code}: ${res.output#[-600..]}'
	s224_child_ok(n, res.output)
	mut out := S224Run{}
	for line in res.output.split_into_lines() {
		if line.starts_with('APPEND-SEALS-197 ${n} records ') {
			out = S224Run{
				...out
				fg: int(s224_field(line, 'appending thread '))
			}
		}
		if line.starts_with('APPEND-LIVE-224 ${n} records ') {
			out = S224Run{
				...out
				live: s224_field(line, ': live ') / 1048576.0
			}
		}
		if line.starts_with('APPEND-FLOOR-224 ${n} records ') {
			out = S224Run{
				...out
				floor: s224_field(line, ': floor ') / 1048576.0
				fk:    int(s224_field(line, 'the least live of '))
			}
		}
		if line.starts_with('APPEND-SPLIT-197 ${n} records ') {
			k := 'append-all + close '
			i := line.index(k) or { -1 }
			if i >= 0 {
				f := line[i + k.len..].fields()
				if f.len >= 3 {
					out = S224Run{
						...out
						ns: f[2].f64()
					}
				}
			}
			j := line.index(' collections;') or { -1 }
			if j > 0 {
				c := line[..j].fields()
				out = S224Run{
					...out
					cyc: c.last().f64() * 1000.0 / f64(n)
				}
			}
		}
		if line.starts_with('APPEND-SPAN-197 ${n} records ') {
			out = S224Run{
				...out
				peak: s224_field(line, "process peak at the append's close ")
			}
		}
	}
	assert out.ns > 0 && out.peak > 0, 'the ${n}-record child printed no split or span: ${res.output#[-600..]}'
	if live {
		assert out.live > 0, 'the ${n}-record live child printed no APPEND-LIVE-224: ${res.output#[-600..]}'
		assert out.floor > 0 && out.fk >= 10, 'the ${n}-record live child read its floor over ${out.fk} collections (at least 10; floor ${out.floor:.2f} MB): ${res.output#[-600..]}'
	}
	return out
}

fn s224_mid(rs []S224Run) S224Run {
	return S224Run{
		ns:   s186r_mid_f(rs.map(it.ns))
		peak: s186r_mid_f(rs.map(it.peak))
		live: s186r_mid_f(rs.map(it.live))
		fg:   int(s186r_mid_f(rs.map(f64(it.fg))))
		cyc:  s186r_mid_f(rs.map(it.cyc))
		floor: s186r_mid_f(rs.map(it.floor))
		fk:   int(s186r_mid_f(rs.map(f64(it.fk))))
	}
}

fn s186r_min_f(xs []f64) f64 {
	mut s := xs.clone()
	s.sort()
	return s[0]
}

fn s224_spread(rs []S224Run) string {
	return rs.map('${it.live:.2f}').join(' / ')
}

fn s224_floors(rs []S224Run) string {
	return rs.map('${it.floor:.2f}').join(' / ')
}

fn test_the_append_growth_224() {
	if os.getenv('CX_S197_LIMITS_CHILD') != '' || os.getenv('CX_S197_SPAN') != '' {
		return
	}
	pk0, _ := s197_res()
	if pk0 == 0 {
		println('APPEND-GROWTH-224 skipped: no resident read on this platform')
		return
	}
	is_prod := $if prod { true } $else { false }
	if !is_prod {
		println("APPEND-GROWTH-224 not read: the bars are a -prod build's numbers (the close cell builds -prod)")
		return
	}
	effects := if os.getenv('CX_S224_EFFECTS') == 'on' { 'on' } else { 'off' }
	os.setenv('CX_S224_EFFECTS_OFF', if effects == 'off' { '1' } else { '' }, true)
	timed := os.getenv('CX_S224_TIMED') == '1'
	mut rows := map[int]S224Run{}
	for n in [768000, 3000000, 12000000] {
		mut rs := []S224Run{}
		for _ in 0 .. 3 {
			rs << s224_run(n, false)
		}
		rows[n] = s224_mid(rs)
	}
	mut lrs := map[int][]S224Run{}
	for n in [3000000, 12000000] {
		for _ in 0 .. 3 {
			lrs[n] << s224_run(n, true)
		}
	}
	a, b, c := rows[768000], rows[3000000], rows[12000000]
	lb, lc := s224_mid(lrs[3000000]), s224_mid(lrs[12000000])
	bar_t := 1.40 * a.ns
	g_p := c.peak - b.peak
	bar_p := s224_g_main_mb + 0.5
	lmin := s186r_min_f(lrs[3000000].map(it.live))
	bar_l := lmin + 0.5
	tl := if timed { '<= ${bar_t:.0f}' } else { 'not judged: CX_S224_TIMED unset' }
	line := 'APPEND-GROWTH-224 effects=${effects}: bar P peak growth ${g_p:.2f} MB 3,000,000 -> 12,000,000 (<= ${bar_p:.2f} = G_main ${s224_g_main_mb:.2f} + 0.5; peaks ${b.peak:.2f} / ${c.peak:.2f} MB); bar L live ${lc.live:.2f} MB at 12,000,000, median (<= ${bar_l:.2f} = the least 3,000,000 child ${lmin:.2f} + 0.5; median at 3,000,000 ${lb.live:.2f}; runs ${s224_spread(lrs[3000000])} | ${s224_spread(lrs[12000000])}); bar T ${c.ns:.0f} ns a record at 12,000,000 (${tl}; ${a.ns:.0f} at 768,000, ${b.ns:.0f} at 3,000,000); appending-thread seals ${a.fg} / ${b.fg} / ${c.fg}; collections a 1,000 records ${a.cyc:.2f} / ${b.cyc:.2f} / ${c.cyc:.2f}; peak at 768,000 ${a.peak:.2f} MB (median of 3 a size)'
	println(line)
	p := os.getenv('CX_S224_OUT')
	if p != '' {
		mut f := os.open_append(p) or { panic(err) }
		f.writeln(line) or {}
		f.close()
	}
	// bar L is a PRINT, not an assert (RULED design-store224e 15:00 ET 12-20, S13): the row cannot be
	// read idle — a finished seal job's blobs stay live until the next flush installs them, and the
	// figure moves with the job in flight at the sample (1.47-3.01 MB at 9-13 M records on quiet
	// box-p, STREAMS-box-p/state/measure/ds226c/p2/log). Its own read is S15.
	if lc.live > bar_l {
		println('APPEND-GROWTH-224 bar L (a print, not judged): the live heap ${lc.live:.2f} MB at 12,000,000 (median of 3) over ${bar_l:.2f} (the least of 3 at 3,000,000 ${lmin:.2f} + 0.5)')
	}
	// bar L, S15 (DESIGN-224 rev 5, design-store224e 15:00 ET 12-20): the floor of the live heap over
	// the last 1,000,000 records (APPEND-FLOOR-224), the median of the 3 live children a size, grows
	// <= 0.5 MB from 3,000,000 to 12,000,000 records. CX_S224_PLANT=1 (a held 2 MB buffer a
	// 1,000,000 records) is its red.
	plant := if os.getenv('CX_S224_PLANT') == '1' { ' PLANT' } else { '' }
	bar_f := lb.floor + 0.5
	fline := 'APPEND-FLOOR-GROWTH-224${plant}: bar L floor ${lc.floor:.2f} MB at 12,000,000 (<= ${bar_f:.2f} = ${lb.floor:.2f} at 3,000,000 + 0.5; the least live of the collections taken every 100,000 records over the last 4,000,000 (never the first 1,000,000), median of 3 children; runs ${s224_floors(lrs[3000000])} | ${s224_floors(lrs[12000000])}; collections ${lb.fk} / ${lc.fk})'
	println(fline)
	if p != '' {
		mut ff := os.open_append(p) or { panic(err) }
		ff.writeln(fline) or {}
		ff.close()
	}
	assert lc.floor <= bar_f, 'bar L: the floor of the live heap ${lc.floor:.2f} MB at 12,000,000 over ${bar_f:.2f} (${lb.floor:.2f} at 3,000,000 + 0.5)'
	// bar P is judged after bar L: under CX_S224_PLANT=1 both are over, and the plant is bar L's red.
	assert g_p <= bar_p, 'bar P: peak growth ${g_p:.2f} MB from 3,000,000 to 12,000,000 over ${bar_p:.2f} (G_main ${s224_g_main_mb:.2f} + 0.5)'
	if timed {
		assert c.ns <= bar_t, 'bar T: ${c.ns:.0f} ns a record at 12,000,000 over ${bar_t:.0f} (1.40 x 768,000)'
	}
}
