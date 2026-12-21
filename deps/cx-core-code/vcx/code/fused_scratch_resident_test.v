module code

import os

// fused_scratch_resident_test.v — cx-core-code#273 piece P1a (design-core273b's PIECES [3]: the
// load on the pool). A one-run TPC-H program paid, in its timed window, for threads it started for
// the first time: the load ran each part and each dictionary's reindex as a thread of its own, and
// the kept workers were started by the program's first grouped pass. Now the load's parts and
// reindexes run on the kept workers, the load starts them, and a grouped pass's merge and lane
// folds run on them too (fw_run_pass, where each was a thread). So after a load the first and the
// second grouped pass start no thread: g_fused_threads reads as the load left it
// (g_fused_load_threads_at). Every answer is the walker's, at 1, 4 and 16 workers.

fn fsr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// rs.csv, 300,000 rows (five chunks): `ok` 1 .. 60,000; `sk` 0 .. 399; `st` F / O / P; `q`
// 1 .. 50; `px` a price of two decimals
fn fsr_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,st,q,px'
	mut x := u64(273001)
	for i in 0 .. 300000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		st := ['F', 'O', 'P'][int(r[0] % 3)]
		sb << '${i / 5 + 1},${r[1] % 400},${st},${r[2] % 50 + 1},${r[0] % 100000 / 100}.${r[2] % 100:02}'
	}
	p := os.join_path(dir, 'rs.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

// a load, then two grouped passes over the loaded list: a filtered count by a field, and the
// sums and a mean of a price by a text
fn fsr_prog(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], st: \$r.st, q: [cast \$r.q :int], px: [cast \$r.px :float]}]]]\n' +
		'      [= \$a [?to-array [?for [in \$l \$li] [where [> \$l.q 10]] [group-by \$l.sk] [order-by \$count desc \$key] [limit 20] [yield {sk: \$key, n: \$count}]]]]\n' +
		'      [= \$b [?to-array [?for [in \$l \$li] [where [< \$l.q 40]] [= \$px \$l.px] [= \$q \$l.q] [group-by \$l.st] [order-by \$key] [yield {st: \$key, n: \$count, t: [\$sum \$group/px], m: [\$math:mean \$group/px], q: [\$sum \$group/q]}]]]]\n' +
		'  (\$a, \$b)]\n'
}

fn test_after_a_load_the_first_and_second_grouped_pass_start_no_thread() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-resident-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_scratch_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	prog := fsr_prog(fsr_csv(dir))
	want := fsr_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), want.limit(300)
	// -4: a pass's paged scratch on this small list too (g_fa_scratch_min)
	for w in [1, 4, 16, -4] {
		g_fa_scratch_min = if w < 0 { 65536 } else { 0 }
		g_fused_workers = if w < 0 { -w } else { w }
		// twice: the second program's load and passes find the first one's workers
		for run in 0 .. 2 {
			loads := g_fused_load_runs
			runs := g_fused_runs
			got := fsr_eval(prog, false)
			assert got == want, 'workers ${w} run ${run}: the fused answer differs from the walker\'s'
			assert g_fused_load_runs == loads + 1, 'workers ${w} run ${run}: the list was not loaded by the fused load'
			assert g_fused_runs >= runs + 3, 'workers ${w} run ${run}: the two grouped passes did not run fused (${g_fused_runs - runs - 1})'
			threads := g_fused_threads - g_fused_load_threads_at
			assert threads == 0, 'workers ${w} run ${run}: the grouped passes after the load started ${threads} threads'
		}
	}
}

// P3r's streamed pass (cx-core-code#309 piece P1, P1a r2): TPC-H q01's shape — a [where], two key
// parts, summed float columns the worker that scans a range folds (fl_stream_finish) — and the
// same with an int column summed beside them, whose merge ranges run beside pass 2. After a load
// neither the first nor the second such pass starts a thread; the answers are the walker's at 1,
// 4 and 18 workers.
fn fsr_csv_li(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'f,s,d,qty,price,disc,n'
	mut x := u64(309001)
	for _ in 0 .. 300000 {
		mut r := []u64{len: 7}
		for j in 0 .. 7 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		day := '199${r[2] % 9}-0${r[3] % 9 + 1}-1${r[4] % 9}'
		sb << '${['A', 'N', 'R'][int(r[0] % 3)]},${['F', 'O'][int(r[1] % 2)]},${day},${r[5] % 50 + 1}.5,${f64(r[6] % 10000000) / 100.0:.2f},0.0${r[4] % 10},${r[3] % 1000}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fsr_prog_q1(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], n: [cast \$r.n :int]}]]]\n' +
		'      [= \$a [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'          [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'          [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'          [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch], aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n' +
		'      [= \$b [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'          [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'          [group-by (\$l.s, \$l.f)] [order-by \$key]\n' +
		'          [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n' +
		'  (\$a, \$b)]\n'
}

fn test_after_a_load_the_streamed_pass_starts_no_thread() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-resident-q1-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	prog := fsr_prog_q1(fsr_csv_li(dir))
	want := fsr_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), want.limit(300)
	for w in [1, 4, 18] {
		g_fused_workers = w
		for run in 0 .. 2 {
			loads := g_fused_load_runs
			streams := g_fl_lane_streams
			got := fsr_eval(prog, false)
			assert got == want, 'q1 workers ${w} run ${run}: the fused answer differs from the walker\'s'
			assert g_fused_load_runs == loads + 1, 'q1 workers ${w} run ${run}: the list was not loaded by the fused load'
			assert g_fl_lane_streams >= streams + 2, 'q1 workers ${w} run ${run}: the float folds waited for the scan (${g_fl_lane_streams - streams} streamed passes)'
			threads := g_fused_threads - g_fused_load_threads_at
			assert threads == 0, 'q1 workers ${w} run ${run}: the streamed passes after the load started ${threads} threads'
		}
	}
}

// The kept-split pass with merge ranges (design-core309f 06:30 ET 12-03): the float lanes fold
// with the groups split over the workers (fl_lane_split) and the int sum's merge ranges run in its
// bucketing pass, beside it — t ranges + up to t merge ranges, one pass. Today's fact (the switch
// at 0): the load starts t - 1 workers and that pass starts the rest inside the statement. With
// CX_FUSED_POOL_WIDE=1 (g_fw_pool_wide) the load starts 2t - 1 and the pass starts no thread.
fn test_the_kept_split_pass_with_merge_ranges_starts_no_thread_with_the_wide_pool() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-resident-split-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_stream_off = false
		g_fl_lane_split_min = 0
		g_fw_pool_wide = false
	}
	caps_set_all()
	effects_trace_disable()
	g_fl_lane_stream_off = true
	g_fl_lane_split_min = 1000
	prog := fsr_prog_q1(fsr_csv_li(dir))
	want := fsr_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), want.limit(300)
	// [wide, workers]. The kept workers never stop, so each case is wider than the one before it:
	// the tests above leave 17 kept (the q1 load at 18 workers); at 13 workers this pass asks for
	// 13 + 6 parts (six groups: six merge ranges) and starts 1 more; then at 18 it asks for 18 + 6,
	// past the 18 kept — only the wide load (2 x 18 - 1) has them parked.
	for c in [[0, 13], [1, 18], [1, 4]] {
		g_fw_pool_wide = c[0] == 1
		g_fused_workers = c[1]
		for run in 0 .. 2 {
			splits := g_fl_lane_splits
			got := fsr_eval(prog, false)
			assert got == want, 'split wide ${c[0]} workers ${c[1]} run ${run}: the fused answer differs from the walker\'s'
			assert g_fl_lane_splits > splits, 'split wide ${c[0]} workers ${c[1]} run ${run}: the lanes did not fold split over the workers'
			threads := g_fused_threads - g_fused_load_threads_at
			if c[0] == 0 && run == 0 {
				// today's fact: the pass's merge ranges find no parked worker
				assert threads > 0, 'split wide 0 workers 13 run 0: the pass started no thread (the gap closed without the switch?)'
				continue
			}
			assert threads == 0, 'split wide ${c[0]} workers ${c[1]} run ${run}: the kept-split pass after the load started ${threads} threads'
		}
	}
}
