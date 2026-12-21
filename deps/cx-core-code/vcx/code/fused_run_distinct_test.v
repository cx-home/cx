module code

import os

// fused_run_distinct_test.v — cx-core-code#309 (cx pivots TPC-H q21, cx build --native): a
// grouping by an int key in order (the run pass, FaPlan.runs) whose int column is read by
// [$count [$distinct $group/X]] alone counts each group's distinct values straight from the
// column — a group of a key in order is one range of rows — on the workers, a range of groups
// a worker (fa_run_dis_range). The column was laid out per group first: at SF1 on box-p (cell
// box-p-cea28, core b5fa5153, cx build --native, 1 ms samples, W/sym28) q21's $lates and
// $supps spent fa_place 24 and fa_fold 26 of their workers' ms beside fa_scan's 58 for two
// groupings of 6 million lines into 1.5 million order keys — a copy of the column into a
// layout that is the column's own order. The answers are the walker's bytes on 1, 2, 4 and 5
// workers (300,000 rows, five chunks): runs of 1 to 9 rows and one of 150,000 (the sorted
// count), runs across two workers' ranges, negative values, a [where] before the grouping, a
// distinct count beside a sum of another column, two distinct counts, a column also summed
// (it keeps its layout), and CX_FUSED_RUN_DISTINCT=0 (g_fa_run_dis_off).

fn frd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on; `sk` 0 .. 39, `n` -20 .. 19, `q` 1 .. 50
fn frd_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,n,q,rd,cd'
	mut x := u64(309051)
	mut key := i64(-900)
	mut left := 4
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
		sb << '${key},${r[2] % 40},${i64(r[3] % 40) - 20},${r[1] % 50 + 1},${r[0] % 30},${r[3] % 30}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frd_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], n: [cast \$r.n :int], q: [cast \$r.q :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int]}]]]\n'
}

fn test_a_run_grouping_counts_distinct_values_from_the_column() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-distinct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_dis_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := frd_head(frd_csv(dir))
	progs := {
		// q21's $supps: each key's distinct count in a [?to-map], read back
		'map':   h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$present [\$map:get \$m 999999]])]\n'
		// q21's $lates: the late lines' distinct suppliers
		'lates': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900])]\n'
		// negative values, a sum of another column and the count beside the distinct count
		'recs':  h +
			'  [?to-array [?for [in \$l \$li] [= \$d \$l.n] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/d]], sq: [\$sum \$group/q], c: \$count}]]]]\n'
		// two distinct counts
		'two':   h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$d \$l.n] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], b: [\$count [\$distinct \$group/d]]}]]]]\n'
		// a column read by a distinct count and a max: it keeps its layout
		'mixed': h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], m: [\$max \$group/s]}]]]]\n'
	}
	for name, prog in progs {
		want := frd_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_run_dis_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				got := frd_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
			}
		}
	}
	g_fa_run_dis_off = false
	// the counts were read from the column (else the assertions above read the layout's fold)
	g_fused_workers = 4
	for name in ['map', 'recs', 'two'] {
		before := g_fa_run_distinct
		frd_eval(progs[name], false)
		assert g_fa_run_distinct > before, '${name} workers 4: the distinct counts were folded from a layout'
	}
	// a column also read by [$max] is laid out as before
	before := g_fa_run_distinct
	frd_eval(progs['mixed'], false)
	assert g_fa_run_distinct == before, 'mixed workers 4: a column with another reader took the run count'
	// the switch
	g_fa_run_dis_off = true
	off0 := g_fa_run_distinct
	frd_eval(progs['map'], false)
	assert g_fa_run_distinct == off0, 'map workers 4 off: CX_FUSED_RUN_DISTINCT=0 read the column'
}
