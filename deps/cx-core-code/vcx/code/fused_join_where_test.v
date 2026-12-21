module code

import os

// fused_join_where_test.v — cx-core-code#309 (cx pivots TPC-H q14, cx build --native): a join
// bound by a [?let] whose one reader keeps only the records its leading [where]s admit,
//
//   [= $j [?for [in $l $li] [in $p $pt] [where [= $l.l_partkey $p.p_partkey]]
//           [yield {d: $l.l_shipdate, price: $l.l_extendedprice, disc: $l.l_discount, type: $p.p_type}]]]
//   [= $sep [?to-array [?for [in $r $j] [where [>= $r.d "1995-09-01"]] [where [< $r.d "1995-10-01"]] …]]]
//
// probes and gathers only the left rows those [where]s keep, when they read fields the yield takes
// from the join's first list: the reader judges the same [where]s again on the records it is
// handed, so it reads the same records in the same order. q14 joined and gathered all 6 million
// lines (four columns) to keep one month of them: 15.4 ms at SF1 on box-p against the best tool's
// 2.0 (cell box-p-cea22; all of it on the join's workers — fj_probe 37, the gather 57 of 154
// samples). Anything else joins every row, as before: two readers, a [$count] of the join, a
// [where] on a field of the second list, a [where] after a binding, a [where] that reads another
// name, a [where] that keeps most rows. The answers stay the walker's bytes on 1 and 4 workers.

fn fjw_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 70,000 rows, two chunks (k 1 .. 600, a date, an int, a float); y: 300 rows (k 1 .. 600 by twos) —
// the walker reads every pair of the two lists for each case, so the lists are no longer than the
// cases need
fn fjw_csvs(dir string) (string, string) {
	mut xs := []string{cap: 70001}
	xs << 'k,d,c,v1'
	mut x := u64(309038)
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

fn fjw_prog(px string, py string, body string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], d: \$r.d, c: [cast \$r.c :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'      [= \$lim 1]\n' +
		'      [= \$j [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {dd: \$a.d, cc: \$a.c, price: \$a.v1, type: \$b.e, v2: \$b.v2}]]]\n' +
		'    ${body}]\n'
}

fn test_a_joins_one_readers_wheres_keep_the_left_rows_it_probes() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-where-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_pre_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjw_csvs(dir)
	y := '[yield {rev: [* \$r.price \$r.v2], t: \$r.type}]]]'
	// each case: the let's body and whether the join probes the kept left rows only
	cases := {
		// q14: one month of the dates
		'q14':    ['[?to-array [?for [in \$r \$j] [where [>= \$r.dd "1995-09-01"]] [where [< \$r.dd "1995-10-01"]] ${y}', 'pre']
		// an int field of the first list, then a field of the second (judged by the reader alone)
		'int':    ['[?to-array [?for [in \$r \$j] [where [< \$r.cc 3]] [where [= \$r.type "PROMO1"]] ${y}', 'pre']
		// the reader bound and read twice, as q14's $sep
		'sep':    ['[?let [= \$sep [?to-array [?for [in \$r \$j] [where [>= \$r.dd "1998-06-01"]] ${y}] ([\$sum [?for [in \$s \$sep] [yield \$s.rev]]], [\$count \$sep])]', 'pre']
		// a grouping as the reader
		'group':  ['[?to-array [?for [in \$r \$j] [where [= \$r.cc 7]] [= \$q \$r.price] [group-by \$r.type] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/q], n: \$count}]]]', 'pre']
		// no row kept
		'none':   ['[\$count [?to-array [?for [in \$r \$j] [where [> \$r.dd "2001-01-01"]] ${y}]', 'pre']
		// a [where] that keeps most rows: every row probed
		'most':   ['[\$count [?to-array [?for [in \$r \$j] [where [>= \$r.dd "1992-06-01"]] ${y}]', 'all']
		// a field of the second list first: nothing to keep on the first
		'right':  ['[\$count [?to-array [?for [in \$r \$j] [where [= \$r.type "PROMO1"]] [where [< \$r.cc 3]] ${y}]', 'all']
		// two readers
		'two':    ['([\$count [?to-array [?for [in \$r \$j] [where [< \$r.cc 3]] ${y}], [\$count [?to-array [?for [in \$r \$j] [where [< \$r.cc 5]] ${y}])', 'all']
		// the join counted
		'count':  ['([\$count \$j], [\$count [?to-array [?for [in \$r \$j] [where [< \$r.cc 3]] ${y}])', 'all']
		// a [where] after a binding
		'bound':  ['[\$count [?to-array [?for [in \$r \$j] [= \$q \$r.cc] [where [< \$q 3]] ${y}]', 'all']
		// a [where] that reads a name the let binds after the join (and a name of that spelling
		// is bound outside, to another value): the reader's alone
		'later':  ['[?let [= \$lim 3] [\$count [?to-array [?for [in \$r \$j] [where [< \$r.cc \$lim]] ${y}]]', 'all']
		// no [where]
		'plain':  ['[\$count [?to-array [?for [in \$r \$j] ${y}]', 'all']
	}
	for name, c in cases {
		prog := fjw_prog(px, py, c[0])
		want := fjw_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			pre0 := g_fj_pre_joins
			got := fjw_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fused_runs > runs0, '${name} workers ${w}: no fused pass took the join'
			if c[1] == 'pre' {
				assert g_fj_pre_joins > pre0, '${name} workers ${w}: the join probed rows its one reader drops'
			} else {
				assert g_fj_pre_joins == pre0, '${name} workers ${w}: the join dropped rows a reader may read'
			}
		}
		// the switch: every row probed, the same bytes
		g_fj_pre_off = true
		g_fused_workers = 4
		pre0 := g_fj_pre_joins
		got := fjw_eval(prog, false)
		g_fj_pre_off = false
		assert got == want, '${name} off: fused answer differs from the walker\'s'
		assert g_fj_pre_joins == pre0, '${name} off: the join kept left rows'
	}
}
