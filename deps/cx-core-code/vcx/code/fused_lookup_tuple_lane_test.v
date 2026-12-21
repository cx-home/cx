module code

import os

// fused_lookup_tuple_lane_test.v — cx-core-code#309 (cx pivots TPC-H q20 / q09, cx build --native):
// a lookup column whose key is a tuple of int kernels ([$map:get $shipped ($x.ps_partkey,
// $x.ps_suppkey)]) probes its table on raw lanes (fl_lookup_tuple_lane): each row's parts read from
// the parts' vectors in place, hashed as fl_lookup_hash hashes them and compared in the table's own
// cells. It probed a row at a time through fl_lookup_find — the row's parts copied into an array,
// each cell written and read under a bounds check (array_set 28, fl_lookup_find 20 and memmove 22
// of the scan workers' 162 samples in q20 at SF1 on box-p, cell box-p-cea22, 1 ms samples). The
// answers stay the walker's bytes on 1 and 4 workers: two and three parts with a negative member,
// an int and a float value, a tuple the map does not hold (the walker's absence), a probe, a part
// that is itself a lookup; with the lane off, the same bytes.

fn ftl_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v,n'
	mut x := u64(309041)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${int(r % 50)},${i64(r % 7) - 3},${r % 1000}.5,${r % 91}'
	}
	return sb.join('\n') + '\n'
}

fn ftl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_tuple_keyed_lookup_probes_on_lanes() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lookup-tuple-lane-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, ftl_csv(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float], n: [cast \$r.n :int]}]]]\n      [= \$byb [?for-map [in \$x \$rs] [yield-map \$x.a \$x.b]]]\n      [= \$m2 [?for-map [in \$x \$rs] [yield-map (\$x.a, \$x.b) \$x.n]]]\n      [= \$mf [?for-map [in \$x \$rs] [where [< \$x.b 25]] [yield-map (\$x.a, \$x.b) \$x.v]]]\n      [= \$m3 [?for-map [in \$x \$rs] [yield-map (\$x.a, \$x.c, \$x.b) \$x.n]]]\n"
	// [0] the program, [1] 'lane': the pass reads the tuple lookup as a column of every row
	progs := {
		// every row's tuple held: an int value summed
		'two':   ['[?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$m2 (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w], n: \$count}]]]', 'lane']
		// three parts, a negative member
		'three': ['[?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$m3 (\$x.a, \$x.c, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w], n: \$count}]]]', 'lane']
		// q20's $holders: the probe, then the float value under arithmetic
		'probe': ['[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$mf (\$x.a, \$x.b)]]] [where [> \$x.v [* 0.5e0 [\$map:get \$mf (\$x.a, \$x.b)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// a tuple the map does not hold under a binding: the walker's absence
		'miss':  ['[?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$mf (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]', '']
		// the parts swapped: no row's tuple held
		'none':  ['[?to-array [?for [in \$x \$rs] [where [not [\$present [\$map:get \$m2 (\$x.b, \$x.a)]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]', '']
		// a part that is itself a lookup of an int
		'part':  ['[?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$m2 (\$x.a, [\$map:get \$byb \$x.a])]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w], n: \$count}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := ftl_eval(prog, true)
		if name != 'miss' {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_tuple_lanes
			fused := ftl_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'lane' {
				assert g_fl_tuple_lanes > before, '${name} on ${workers}: the tuple lookup probed a row at a time'
			}
		}
		// the switch: a row at a time, the same bytes
		g_fl_tuple_lane_off = true
		g_fused_workers = 4
		before := g_fl_tuple_lanes
		off := ftl_eval(prog, false)
		g_fl_tuple_lane_off = false
		assert walk == off, '${name} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_tuple_lanes == before, '${name} off: a lane probed'
	}
}
