module code

import os

// fused_cmp_narrow_test.v — cx-core-code#273 piece 151 (cmp_narrow; TPC-H q20, cx build --native):
// a [where [$present …]] narrows the rows the [where]s after it read. fl_scan's kept-row loop reads
// a row's comparisons in order and stops at the first that drops it, so a later comparison is only
// ever read at the rows every earlier one kept; q20's $holders reads [> $x.ps_availqty [* 0.5e0
// [$map:get $shipped (pk, sk)]]] after the presence of the same tuple, which keeps ~2 % of the
// partsupp rows, yet the value was looked up and multiplied for every row of the chunk (box-1 arm64
// q20 x20, prof-ce273b, core 9de808eb: fl_lookup_vec < fl_vec < fl_vec_view < fl_flt_operand,
// fl_lookup_tuple_lane 182 + array_set 115 + memmove 65 of the query's 1,273 self samples). Here the
// float fold reads the tuple lookup at the narrowed rows only (fl_kop's lookup operand, the kept
// fold of piece 129). The answers stay the walker's bytes on 1 and 4 workers: q20's shape, a single
// int key, a [not] of the presence, a later comparison of an int fold (no float: the full read), a
// float product under + (its FMA: the full read), a table holding every row (too many rows kept to narrow), a text comparison after the presence;
// with the switch off, the same bytes and no narrowed fold.

fn fcn_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v,n,s'
	mut x := u64(273151)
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

fn fcn_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_presence_where_narrows_the_rows_later_wheres_read() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-cmp-narrow-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fcn_csv(100000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float], n: [cast \$r.n :int], s: \$r.s}]]]\n      [= \$few [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.v] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$one [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.v] [group-by \$x.a] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$fewi [?to-map [?for [in \$x \$rs] [where [< \$x.a 300]] [= \$q \$x.n] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n      [= \$all [?to-map [?for [in \$x \$rs] [= \$q \$x.v] [group-by (\$x.a, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]\n"
	// [0] the program, [1] 'narrow': a later [where]'s float fold reads the narrowed rows only
	progs := {
		// q20's $holders: the probe, then the float value under arithmetic, ~1.5 % of rows held
		'q20':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [where [> \$x.n [* 0.05e0 [\$map:get \$few (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', 'narrow']
		// the same over a float field and a sum of the fold, as a grouped [yield] reads it
		'q20f': ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [where [< \$x.v [* 0.25e0 [+ 10.0e0 [\$map:get \$few (\$x.a, \$x.b)]]]]] [= \$t \$x.v] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/t], n: \$count}]]]', 'narrow']
		// a float product written as an operand of + (fl_arith_fused's FMA, not the kept fold's): read as before
		'fma':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [where [< \$x.v [+ 10.0e0 [* 0.25e0 [\$map:get \$few (\$x.a, \$x.b)]]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// one int key
		'one':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$one \$x.a]]] [where [> \$x.n [* 0.01e0 [\$map:get \$one \$x.a]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', 'narrow']
		// the [not] of the probe keeps nearly every row: no narrowed fold, the answer as before
		'not':  ['[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$few (\$x.a, \$x.b)]]]] [where [> \$x.v 500.0e0]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// an int fold after the probe (no float operand): read as before
		'int':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$fewi (\$x.a, \$x.b)]]] [where [> [* 3 \$x.n] [\$map:get \$fewi (\$x.a, \$x.b)]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// every row's tuple held: too many rows kept to narrow
		'all':  ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$all (\$x.a, \$x.b)]]] [where [> \$x.v [* 0.5e0 [\$map:get \$all (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// a text comparison after the probe, and a third [where] of the fold
		'text': ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$few (\$x.a, \$x.b)]]] [where [not [= \$x.s "B"]]] [where [> \$x.n [* 0.05e0 [\$map:get \$few (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', 'narrow']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fcn_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_cmp_narrow
			fused := fcn_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'narrow' {
				assert g_fl_cmp_narrow > before, '${name} on ${workers}: no later [where] read the narrowed rows only'
			} else {
				assert g_fl_cmp_narrow == before, '${name} on ${workers}: a later [where] read narrowed rows'
			}
		}
		// the switch: every comparison over the rows the selection kept, the same bytes
		g_fl_cmp_narrow_off = true
		g_fused_workers = 4
		before := g_fl_cmp_narrow
		off := fcn_eval(prog, false)
		g_fl_cmp_narrow_off = false
		assert walk == off, '${name} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_cmp_narrow == before, '${name} off: a later [where] read narrowed rows'
	}
}
