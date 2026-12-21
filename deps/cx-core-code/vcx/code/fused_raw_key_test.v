module code

import os

// fused_raw_key_test.v — cx-core-code#309 (cx pivots TPC-H q21, cx build --native): a run
// pass's two reads of an int key column read the column's values at their width, not a call a
// row: the in-order check of the key (fa_asc_range, on the workers by chunk range) compares a
// block of rows with no branch a row, and the distinct count of a key in order
// (fa_run_dis_range) copies a group's values a chunk segment at a time. At SF1 on box-p (cell
// box-p-cea29, core 4e21246b, cx build --native, 1 ms samples, W/sym29) q21's workers spent
// fa_asc_range 19 and fa_run_dis_range 32 ms, each through cx.Column.int_value for every row of
// 6 million. The answers are the walker's bytes on 1, 2, 4 and 5 workers (300,000 rows, five
// chunks): a key in order, a key with one row out of order near the list's end, one with a row
// out of order at a chunk's first row, groups of 1 to 9 rows and one of 150,000 (it spans
// chunks), negative values; and CX_FUSED_RAW_KEY=0 (g_fa_raw_key_off).

fn frk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows: `ok` in order from -900 (runs of 1 to 9 rows, one of 150,000 from row 70,000);
// `ob` = ok but row 299,990 is ok - 5; `oc` = ok but rows 120,000 and 180,000 (a chunk's first
// row when chunks are 60,000 rows) are ok - 5 and the next chunk's rows go on; `sk` 0 .. 39,
// `n` -20 .. 19, `q` 1 .. 50
fn frk_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,ob,oc,sk,n,q'
	mut x := u64(309058)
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
		ob := if i == 299990 { key - 5 } else { key }
		oc := if i == 120000 || i == 180000 { key - 5 } else { key }
		sb << '${key},${ob},${oc},${r[2] % 40},${i64(r[3] % 40) - 20},${r[1] % 50 + 1}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frk_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ob: [cast \$r.ob :int], oc: [cast \$r.oc :int], sk: [cast \$r.sk :int], n: [cast \$r.n :int], q: [cast \$r.q :int]}]]]\n'
}

fn test_a_run_pass_reads_its_int_key_at_the_column_width() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-raw-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
		g_fa_raw_key_off = false
	}
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	h := frk_head(frk_csv(dir))
	progs := {
		// q21's $supps: each key's distinct count in a [?to-map], read back
		'map':  h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$present [\$map:get \$m 999999]])]\n'
		// negative values, a sum of another column and the count beside the distinct count
		'recs': h +
			'  [?to-array [?for [in \$l \$li] [= \$d \$l.n] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/d]], sq: [\$sum \$group/q], c: \$count}]]]]\n'
		// one row out of order near the end: grouped by hash, the same groups
		'late': h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ob] [yield {k: \$key, sq: [\$sum \$group/q], c: \$count}]]]]\n'
		// rows out of order at a chunk's first row
		'edge': h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.oc] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], c: \$count}]]]]\n'
	}
	for name, prog in progs {
		want := frk_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_raw_key_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				got := frk_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
			}
		}
	}
	g_fa_raw_key_off = false
	g_fused_workers = 4
	// the in-order check read the key's values at their width
	for name in ['map', 'recs'] {
		a0 := g_fa_asc_raw
		d0 := g_fa_dis_seg
		frk_eval(progs[name], false)
		assert g_fa_asc_raw > a0, '${name} workers 4: the key was checked a call a row (asc raw ${g_fa_asc_raw - a0})'
		assert g_fa_dis_seg > d0, '${name} workers 4: the distinct values were copied a call a row (segments ${g_fa_dis_seg - d0})'
	}
	// the switch
	g_fa_raw_key_off = true
	a1 := g_fa_asc_raw
	d1 := g_fa_dis_seg
	frk_eval(progs['map'], false)
	assert g_fa_asc_raw == a1 && g_fa_dis_seg == d1, 'map workers 4 off: CX_FUSED_RAW_KEY=0 read the column raw'
}
