module code

import os

// fused_agg_sample_test.v — cx-core-code#309 (cx pivots TPC-H q01, cx build --native): a grouping
// with computed bindings whose [where]s keep most rows is the grouped pass's (fl_agg_filtered
// gathers the kept rows only when they are at most half the list). It learnt that by selecting
// every kept row of the list first — q01's 5.9 of 6.0 million, a row list of 47 MB made on the
// workers and joined on the caller's thread, then dropped: 6 of the caller's 19 ms at SF1 on box-p
// (cell box-p-cea21, core 232877be, 1 ms samples: fs_kept_rows_cmp under fl_agg_filtered). It now
// reads three chunks first — the first, the middle and the last — and leaves the grouped pass a
// list whose sample keeps more than half. The answers stay the walker's bytes on 1 and 4 workers.

fn fas_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'rf,ls,d,q,p,disc,tax'
	mut x := u64(309032)
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${['A', 'N', 'R'][r[0] % 3]},${['F', 'O'][r[1] % 2]},199${r[2] % 7 + 2}-${r[3] % 12 + 1:02}-${r[4] % 28 + 1:02},${r[1] % 50 + 1},${f64(r[2] % 1000000) / 100.0:.2f},0.0${r[0] % 10},0.0${r[3] % 9}'
	}
	return sb.join('\n') + '\n'
}

fn fas_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fas_prog(p string, w string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {rf: \$r.rf, ls: \$r.ls, d: \$r.d, q: [cast \$r.q :float], p: [cast \$r.p :float], disc: [cast \$r.disc :float], tax: [cast \$r.tax :float]}]]]\n" +
		'  [?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [= \$price \$l.p] [= \$dp [* \$l.p [- 1 \$l.disc]]] [= \$ch [* [* \$l.p [- 1 \$l.disc]] [+ 1 \$l.tax]]] [group-by (\$l.rf, \$l.ls)] [order-by \$key] [yield {rf: [\$nth \$key 1], ls: [\$nth \$key 2], sq: [\$sum \$group/qty], sp: [\$sum \$group/price], sd: [\$sum \$group/dp], sc: [\$sum \$group/ch], n: \$count}]]]]'
}

fn test_a_grouping_that_keeps_most_rows_is_left_from_a_sample() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-sample-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_agg_sample_off = false
	}
	p := os.join_path(dir, 'li.csv')
	// 270,000 rows: five chunks
	os.write_file(p, fas_csv(270000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// [0] the [where]s, [1] 'most': the sample keeps more than half; 'few': it does not
	progs := {
		// q01: all but the last months
		'q01':   ['[where [<= \$l.d "1998-09-02"]]', 'most']
		// two [where]s and a comparison of two text fields, most rows kept
		'two':   ['[where [>= \$l.d "1992-02-01"]] [where [<= \$l.d "1998-11-30"]] [where [!= \$l.rf \$l.ls]]', 'most']
		// q11's share: a selective [where]
		'few':   ['[where [>= \$l.d "1998-06-01"]]', 'few']
		'fewer': ['[where [= \$l.rf "R"]] [where [= \$l.ls "F"]] [where [< \$l.ls \$l.rf]]', 'few']
	}
	for name, q in progs {
		prog := fas_prog(p, q[0])
		walk := fas_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_agg_sampled
			runs := g_fused_runs
			fused := fas_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_runs > runs, '${name} on ${workers}: no fused pass took the comprehension'
			if q[1] == 'most' {
				assert g_fl_agg_sampled > before, '${name} on ${workers}: every kept row was selected before the grouped pass'
			} else {
				assert g_fl_agg_sampled == before, '${name} on ${workers}: a selective grouping was left from its sample'
			}
		}
		// the switch: every kept row selected first, the same bytes
		g_fl_agg_sample_off = true
		g_fused_workers = 4
		before := g_fl_agg_sampled
		fused := fas_eval(prog, false)
		g_fl_agg_sample_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_agg_sampled == before, '${name} off: the sample was read'
	}
}
