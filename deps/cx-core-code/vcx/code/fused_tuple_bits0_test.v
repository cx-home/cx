module code

import os

// fused_tuple_bits0_test.v — cx-core-code#273 piece 150 (tuple_bits0; TPC-H q20, cx build --native):
// a tuple-keyed lookup ([$map:get $shipped ($x.ps_partkey, $x.ps_suppkey)]) whose table holds few of
// the first parts the rows bring reads a bit a first-part value before it hashes: a row whose first
// part no tuple of the table has answers the table's absence with no hash and no probe
// (fl_lookup_tuple_lane). q20's $shipped holds the forest parts' ~2 % of partkeys, and both of
// $holders' reads of it went through the full probe for every partsupp row: box-1 arm64 q20 x20
// (prof-ce273b, core 9de808eb) fl_lookup_tuple_lane 383 of the query's 1,273 self samples (201
// under the [where [$present …]], 182 under the [> … [* 0.5e0 …]] read). The answers stay the
// walker's bytes on 1 and 4 workers (each table a grouping's [?to-map], as q20's $shipped): a sparse table probed by every row (q20's two reads, a binding), a negative first part,
// three parts, a first part whose span is too wide for bits (the probe as before), a table that
// holds every row's tuple; with the bits off, the same bytes.

fn ftb_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v,n,w'
	mut x := u64(273150)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${int(r % 20000)},${int((r >> 20) % 40)},${i64(r % 7) - 3},${r % 1000}.5,${r % 91},${i64(r % 5) * 40000000000}'
	}
	return sb.join('\n') + '\n'
}

fn ftb_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_sparse_tuple_table_reads_its_first_parts_bits() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-tuple-bits0-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, ftb_csv(100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float], n: [cast \$r.n :int], w: [cast \$r.w :int]}]]]\n      [= \$few [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.v] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$neg [?to-map [?for [in \$x \$rs] [where [< \$x.a 500]] [= \$q \$x.n] [group-by (\$x.c, \$x.a)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$tri [?to-map [?for [in \$x \$rs] [where [< \$x.a 200]] [= \$q \$x.n] [group-by (\$x.a, \$x.c, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$wide [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.n] [group-by (\$x.w, \$x.a)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$all [?to-map [?for [in \$x \$rs] [= \$q \$x.n] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n"
	// [0] the program, [1] 'bits': a probe reads the first part's bits
	progs := {
		// q20's $holders: the probe, then the float value under arithmetic, ~1.5 % of rows held
		'q20':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [where [> \$x.v [* 0.5e0 [\$map:get \$few (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', 'bits']
		// the sparse table's value under a binding, every row probing (a missing tuple: the walker's absence)
		'bind': ['[?to-array [?for [in \$x \$rs] [= \$t [\$map:get \$few (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', 'bits']
		// a negative first part (c in -3 .. 3)
		'neg':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$neg (\$x.c, \$x.a)]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// three parts, an int value summed under a binding (a missing tuple: the walker's absence)
		'tri':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$tri (\$x.a, \$x.c, \$x.b)]]] [= \$t [\$map:get \$tri (\$x.a, \$x.c, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', '']
		// a first part 0 .. 160,000,000,000: too wide for bits, the probe as before
		'wide': ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$wide (\$x.w, \$x.a)]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// every row's tuple held
		'all':  ['[?to-array [?for [in \$x \$rs] [= \$t [\$map:get \$all (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', '']
		// not held: the [not] of the probe
		'not':  ['[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$few (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := ftb_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_tuple_bits0
			fused := ftb_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'bits' {
				assert g_fl_tuple_bits0 > before, '${name} on ${workers}: no probe read the first part\'s bits'
			} else if name == 'wide' {
				assert g_fl_tuple_bits0 == before, '${name} on ${workers}: a first part too wide for bits read bits'
			}
		}
		// the switch: the probe for every row, the same bytes
		g_fl_tuple_bits0_off = true
		g_fused_workers = 4
		before := g_fl_tuple_bits0
		off := ftb_eval(prog, false)
		g_fl_tuple_bits0_off = false
		assert walk == off, '${name} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_tuple_bits0 == before, '${name} off: a probe read bits'
	}
}
