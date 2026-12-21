module code

import os

// fused_run_count_test.v — cx-core-code#309 (cx pivots TPC-H q21, cx build --native): a grouping
// by an int key in order (the run pass, FaPlan.runs) that sums no int column counts each group's
// rows from its run's length in the pass that opens the groups — a group of a key in order is one
// range of rows, so its count is where the next group opens less where it opened — and writes no
// row's group when no laid-out column reads them. fa_scan wrote every row's group in the opening
// loop and walked every row again to count it (pcnt[pg[i]]++): at SF1 on box-p (cell box-p-cea29,
// core 4e21246b, cx build --native, W/sym29) fa_scan held 43 of q21's 203 worker ms, its two
// count-distinct groupings ($supps, $lates: 6 million lines into 1.5 million order keys) the
// most of it. The answers are the walker's bytes on 1, 2, 4 and 5 workers (300,000 rows, five
// chunks): runs of 1 to 9 rows and one of 150,000 across three chunk boundaries (a range that
// is one group), q21's distinct counts (with the distinct kernel on: no layout; and off: laid
// out), a count alone, an int sum (counted by the sum pass, as before), a float sum, a [where]
// before the grouping, and CX_FUSED_RUN_COUNT=0 (g_fa_run_count_off).

fn frc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows: `ok` in order from -700 (runs of 1 to 9 rows, one of 150,000 from row 70,000);
// `sk` 0 .. 39, `q` 1 .. 50, `v` a float with a fraction of hundredths
fn frc_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,q,v'
	mut x := u64(309063)
	mut key := i64(-700)
	mut left := 3
	for i in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = if i >= 70000 && i < 70010 { 150000 } else { int(r[1] % 9) + 1 }
		}
		left--
		sb << '${key},${r[2] % 40},${r[3] % 50 + 1},${r[1] % 1000}.${r[2] % 100:02}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frc_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n'
}

fn test_a_run_pass_counts_its_groups_from_their_runs() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-count-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_run_dis_off = false
		g_fa_run_count_off = false
		g_fused_workers = 0
		g_fa_run_two_off = false
	}
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	h := frc_head(frc_csv(dir))
	// [0] the program, [1] 'run': the run pass counts it from the runs (no int sum)
	progs := {
		// q21's $supps: each key's count of distinct values in a [?to-map], read back
		'map':   [
			h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -700], [\$present [\$map:get \$m 999999]])]\n',
			'run',
		]
		// q21's $lates: a [where] before the grouping, every group's answer and count in the bytes
		'where': [
			h +
			'  [?to-array [?for [in \$l \$li] [where [> \$l.q 20]] [= \$s \$l.sk] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], c: \$count}]]]]\n',
			'run',
		]
		'cnt':   [
			h +
			'  [?to-array [?for [in \$l \$li] [group-by \$l.ok] [yield {k: \$key, c: \$count}]]]]\n',
			'run',
		]
		// a float sum and a count: no int sum
		'flt':   [
			h +
			'  [?to-array [?for [in \$l \$li] [= \$v \$l.v] [group-by \$l.ok] [yield {k: \$key, sv: [\$sum \$group/v], c: \$count}]]]]\n',
			'run',
		]
		// an int sum: the sum pass counts the rows, as before
		'isum':  [
			h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, sq: [\$sum \$group/q], c: \$count}]]]]\n',
			'',
		]
	}
	for name, q in progs {
		want := frc_eval(q[0], true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		// the distinct kernel on (no layout: no row's group is written) and off (laid out)
		for dis_off in [false, true] {
			g_fa_run_dis_off = dis_off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				direct0 := g_fa_run_direct
				before := g_fa_run_counted
				got := frc_eval(q[0], false)
				assert got == want, '${name} workers ${w} dis_off ${dis_off}: the fused answer differs from the walker\'s'
				if q[1] == 'run' && g_fa_run_direct > direct0 {
					assert g_fa_run_counted > before, '${name} workers ${w} dis_off ${dis_off}: the run pass counted its rows in a second walk (direct chunks ${g_fa_run_direct - direct0})'
				}
			}
		}
	}
	g_fa_run_dis_off = false
	// the run pass took q21's form at all (else the assertion above read nothing)
	g_fused_workers = 4
	direct0 := g_fa_run_direct
	frc_eval(progs['map'][0], false)
	assert g_fa_run_direct > direct0, 'map workers 4: the groups of a key in order were not opened by the run pass'
	// CX_FUSED_RUN_COUNT=0: the second walk, the same answers
	g_fa_run_count_off = true
	for name, q in progs {
		want := frc_eval(q[0], true)
		before := g_fa_run_counted
		got := frc_eval(q[0], false)
		assert got == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_run_counted == before, '${name} off: counted from the runs with the switch off'
	}
}
