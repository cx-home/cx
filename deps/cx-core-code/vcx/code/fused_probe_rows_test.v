module code

import os

// fused_probe_rows_test.v — cx-core-code#309 piece 92 (probe_rows; TPC-H q14, cx build --native): a
// join whose one reader keeps only the left rows its leading [where]s admit (fj_pre_keep, a byte a
// left row) probed only those rows, but read every row's byte to find them: q14's 6 million lines
// for one month of them, fj_probe 131 samples of the query window (cell box-1-cea43, x20 with names
// per repetition, box-1 arm64). The probe now walks each chunk's kept rows found eight bytes a read
// (fj_keep_rows; g_fj_probe_rows counts the joins), in row order, so every match is the one it was.
// No [where], or one that keeps most rows: every row probed, as before. g_fj_probe_rows_off
// (CX_FUSED_PROBE_ROWS=0): every row's byte read, as before. The answers stay the walker's bytes on
// 1, 4 and 5 workers.

fn fpr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 70,000 rows, two chunks (k 1 .. 600, a date, an int, a float); y: 300 rows (k 1 .. 600 by twos) —
// the walker reads every pair of the two lists for each case, so the lists are no longer than the
// cases need
fn fpr_csvs(dir string) (string, string) {
	mut xs := []string{cap: 70001}
	xs << 'k,d,c,v1'
	mut x := u64(309092)
	for _ in 0 .. 70000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		xs << '${r[0] % 600 + 1},199${r[1] % 7 + 2}-${r[2] % 12 + 1:02}-${r[3] % 28 + 1:02},${r[2] % 40},${r[1] % 1000}.${r[2] % 100:02}'
	}
	mut ys := []string{cap: 301}
	ys << 'k,e,v2'
	for i in 0 .. 300 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << '${i * 2 + 1},PROMO${r % 5},${r % 500}.${r % 10}'
	}
	px := os.join_path(dir, 'x.csv')
	py := os.join_path(dir, 'y.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn fpr_prog(px string, py string, body string) string {
	return
		"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], d: \$r.d, c: [cast \$r.c :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'      [= \$lim 1]\n' +
		'      [= \$j [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {dd: \$a.d, cc: \$a.c, price: \$a.v1, type: \$b.e, v2: \$b.v2}]]]\n' +
		'    ${body}]\n'
}

fn test_a_kept_probe_walks_the_kept_rows_alone() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-probe-rows-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_probe_rows_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fpr_csvs(dir)
	y := '[yield {rev: [* \$r.price \$r.v2], t: \$r.type}]]]'
	// each case: the let's body and whether the join's probe walks the kept left rows' list
	cases := {
		// q14: one month of the dates
		'q14':   [
			'[?to-array [?for [in \$r \$j] [where [>= \$r.dd "1995-09-01"]] [where [< \$r.dd "1995-10-01"]] ${y}',
			'rows',
		]
		// an int field of the first list, then a field of the second
		'int':   [
			'[?to-array [?for [in \$r \$j] [where [< \$r.cc 3]] [where [= \$r.type "PROMO1"]] ${y}',
			'rows',
		]
		// a grouping as the reader
		'group': [
			'[?to-array [?for [in \$r \$j] [where [= \$r.cc 7]] [= \$q \$r.price] [group-by \$r.type] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/q], n: \$count}]]]',
			'rows',
		]
		// no row kept
		'none':  [
			'[\$count [?to-array [?for [in \$r \$j] [where [> \$r.dd "2001-01-01"]] ${y}]',
			'rows',
		]
		// no [where]: every row probed, no kept rows
		'plain': ['[\$count [?to-array [?for [in \$r \$j] ${y}]', 'all']
		// a [where] that keeps most rows: every row probed
		'most':  [
			'[\$count [?to-array [?for [in \$r \$j] [where [>= \$r.dd "1992-06-01"]] ${y}]',
			'all',
		]
	}
	for name, c in cases {
		prog := fpr_prog(px, py, c[0])
		want := fpr_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4, 5] {
			g_fused_workers = w
			pr0 := g_fj_probe_rows
			got := fpr_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			if c[1] == 'rows' {
				assert g_fj_probe_rows > pr0, '${name} workers ${w}: the probe read the keep byte of every row'
			} else {
				assert g_fj_probe_rows == pr0, '${name} workers ${w}: a probe of every row walked a list of kept rows'
			}
		}
		g_fj_probe_rows_off = true
		g_fused_workers = 4
		pr0 := g_fj_probe_rows
		got := fpr_eval(prog, false)
		g_fj_probe_rows_off = false
		assert got == want, '${name} off: fused answer differs from the walker\'s'
		assert g_fj_probe_rows == pr0, '${name} off: the probe walked a list of kept rows'
	}
}
