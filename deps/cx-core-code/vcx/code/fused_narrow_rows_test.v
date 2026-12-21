module code

import os

// fused_narrow_rows_test.v — cx-core-code#273 piece 152 (narrow_rows; TPC-H q20, cx build --native):
// the grouped scan reads the rows its leading [where [$present …]]s kept. Piece 151 narrows the rows
// the later comparisons read after each presence comparison (fl_cmp_vecs_narrow), but fl_scan's
// kept-row loop still walked every row the selection kept and asked each presence comparison again
// (box-1 arm64 q20 x20, prof-ce273g, core 892cbe715: fl_cmp_keeps 88 of the query's 646 self samples,
// the first in the query). Here the scan takes the narrowed rows and starts at the first comparison
// after the leading presence ones (a presence never answers -1: no bail moves). The answers stay the
// walker's bytes on 1 and 4 workers: q20's shape, the probe alone under a sum, two probes and a text
// comparison, a value comparison before the probe, a fold over the probe's rows, a [not] probe with a
// lookup binding; with the switch off, the same bytes.

fn fnr_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v,n,s'
	mut x := u64(273152)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${int(r % 20000)},${int((r >> 20) % 40)},${i64(r % 7) - 3},${r % 1000}.5,${r % 91},${[
			'A',
			'B',
			'C',
		][int(r % 3)]}'
	}
	return sb.join('\n') + '\n'
}

fn fnr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_scan_reads_the_rows_its_leading_presence_wheres_kept() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-narrow-rows-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fnr_csv(100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float], n: [cast \$r.n :int], s: \$r.s}]]]\n      [= \$few [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.v] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$one [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.v] [group-by \$x.a] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$fewi [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.n] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$all [?to-map [?for [in \$x \$rs] [= \$q \$x.v] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n"
	// [0] the program, [1] 'narrow': the scan reads the rows its leading presence [where]s kept,
	// 'no': it reads every row the selection kept, '': either (the answer is what is read)
	progs := {
		// q20's $holders: the probe, then the float value under arithmetic
		'q20':   ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [where [> \$x.n [* 0.05e0 [\$map:get \$few (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', 'narrow']
		// the probe alone, a float field summed
		'alone': ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [= \$t \$x.v] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', 'narrow']
		// two probes, then a text comparison
		'two':   ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$all (\$x.a, \$x.b)]]] [where [not [\$present [\$map:get \$few (\$x.a, \$x.b)]]]] [where [not [= \$x.s "B"]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', 'narrow']
		// a value comparison before the probe: not a leading probe, every row read as before
		'after': ['[?to-array [?for [in \$x \$rs] [where [> \$x.n [* 0.5e0 \$x.v]]] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// a summed fold over the probe's rows (its kept values may be the compact ones)
		'fold':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [= \$t [* 2.0e0 \$x.v]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', '']
		// the probe's [not], and a missing value read by a kept row (the walker's absence under a binding)
		'bind':  ['[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$few (\$x.a, \$x.b)]]]] [= \$t [\$map:get \$all (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fnr_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_narrow_rows
			fused := fnr_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'narrow' {
				assert g_fl_narrow_rows > before, '${name} on ${workers}: the scan read every row the selection kept'
			} else if q[1] == 'no' {
				assert g_fl_narrow_rows == before, '${name} on ${workers}: the scan read narrowed rows'
			}
		}
		// the switch: the scan reads every row the selection kept, the same bytes
		g_fl_narrow_rows_off = true
		g_fused_workers = 4
		before := g_fl_narrow_rows
		off := fnr_eval(prog, false)
		g_fl_narrow_rows_off = false
		assert walk == off, '${name} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_narrow_rows == before, '${name} off: the scan read narrowed rows'
	}
}
