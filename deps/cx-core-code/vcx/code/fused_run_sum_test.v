module code

import os

// fused_run_sum_test.v — cx-core-code#309 (cx pivots TPC-H q18, cx build --native): a grouping by
// an int key in order (the run pass, FaPlan.runs) whose float column with no null cell is read by
// [$sum $group/X] alone folds each group's sum straight from the column — a group of a key in
// order is one range of rows, in row order, so the left fold from 0.0 over that range is the
// walker's — on the workers, a range of groups a worker (fa_run_dis_range, beside piece 51's
// distinct counts). The column was laid out per group first: at SF1 on box-p (cell box-p-cea29,
// core 4e21246b, cx build --native, W/sym29) q18's $big spent fa_place 16 and fa_fold 22 of its
// workers' ms beside fa_scan's 29 for 6 million lines into 1.5 million order keys. The answers
// are the walker's bytes on 1, 2, 4 and 5 workers (300,000 rows, five chunks): runs of 1 to 9
// rows and one of 150,000, floats whose sum depends on its order (1e16 beside 0.5s), negative
// values, q18's [where] on the sum after the grouping, a sum beside a distinct count, a column
// also read by [$max] (laid out as before), and CX_FUSED_RUN_SUM=0 (g_fa_run_sum_off).

fn frsum_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows: `ok` in order from -900 (runs of 1 to 9 rows, one of 150,000 from row 70,000);
// `q` a float of 1 .. 50 with a fraction of eighths, now and then 1e16 or -1e16; `sk` 0 .. 39
fn frsum_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,q,sk'
	mut x := u64(309062)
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
		q := match r[3] % 97 {
			0 { '1e16' }
			1 { '-1e16' }
			2 { '-${r[2] % 50 + 1}.375' }
			else { '${r[2] % 50 + 1}.${(r[3] % 8) * 125}' }
		}
		sb << '${key},${q},${r[1] % 40}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frsum_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :float], sk: [cast \$r.sk :int]}]]]\n'
}

fn test_a_run_grouping_sums_a_float_column_from_its_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-sum-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_sum_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := frsum_head(frsum_csv(dir))
	progs := {
		// q18's $big: the sums over 150 in a [?to-map], read back
		'big':   h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [where [> [\$sum \$group/q] 150]] [yield (\$key, [\$sum \$group/q])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900])]\n'
		// every group's sum and count
		'recs':  h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, s: [\$sum \$group/q], c: \$count}]]]]\n'
		// a sum beside a distinct count of another column (piece 51's)
		'dis':   h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$s \$l.sk] [group-by \$l.ok] [yield {k: \$key, s: [\$sum \$group/q], d: [\$count [\$distinct \$group/s]]}]]]]\n'
		// a column also read by [$max]: laid out as before
		'mixed': h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, s: [\$sum \$group/q], m: [\$max \$group/q]}]]]]\n'
	}
	for name, prog in progs {
		want := frsum_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_run_sum_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				got := frsum_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
			}
		}
	}
	g_fa_run_sum_off = false
	// the sums were read from the column (else the assertions above read the layout's fold)
	g_fused_workers = 4
	for name in ['big', 'recs', 'dis'] {
		before := g_fa_run_sums
		frsum_eval(progs[name], false)
		assert g_fa_run_sums > before, '${name} workers 4: the sums were folded from a layout (run groupings ${g_fa_run_groups}, run distinct ${g_fa_run_distinct})'
	}
	// a column also read by [$max] is laid out as before
	before := g_fa_run_sums
	frsum_eval(progs['mixed'], false)
	assert g_fa_run_sums == before, 'mixed workers 4: a column with another reader took the run sum'
	// the switch
	g_fa_run_sum_off = true
	off0 := g_fa_run_sums
	frsum_eval(progs['recs'], false)
	assert g_fa_run_sums == off0, 'recs workers 4 off: CX_FUSED_RUN_SUM=0 read the column'
}
