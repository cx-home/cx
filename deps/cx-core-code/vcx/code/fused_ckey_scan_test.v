module code

import os

// fused_ckey_scan_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a lookup of a map
// whose keys are tuples of ints ([yield-map ($x.a, $x.b) …], TPC-H q09's supply cost by part and
// supplier) reads each key's ints from its canonical image (fl_int_tuple_image) when the kernels
// make the map's table, not one parsed sequence node per entry — each answer as the walker's.
//
// TPC-H q09 at SF0.1: parsing the 4 300 compound keys back to nodes (compound_key_node ->
// parse_sequence_literal) was a quarter of its grouping's samples; q09 1.60x pandas at SF1 on box-1.
// The cases: two ints (q09), three ints with negatives, a map whose tuples mix an int and a text
// (never a two-int probe's: the node arm decides), and a bigint member (the node arm's refusal).

fn fcs_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v'
	mut x := u64(272909)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${r % 50},${i64(r % 7) - 3},${r % 1000}.5'
	}
	return sb.join('\n') + '\n'
}

fn fcs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_lookup_of_an_int_tuple_keyed_map_reads_its_keys_from_their_images() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ckey-scan-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// the map's table read from its entries' key images: what a map the fused map pass did not make
	// with its table takes (the pass keeps the table of an int-tuple map it builds from the columns,
	// fused_map_tuple_test.v — off here)
	g_fm_tuple_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_tuple_off = false
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fcs_csv(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float]}]]]\n"
	cases := {
		// q09: a two-int tuple key, its value read in an arithmetic binding over the kept rows
		'two':   '[= \$m [?for-map [in \$x \$rs] [where [< \$x.b 10]] [yield-map (\$x.a, \$x.b) \$x.v]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m (\$x.a, \$x.b)]]] [= \$w [* [\$map:get \$m (\$x.a, \$x.b)] \$x.v]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]'
		// three ints, a negative member
		'three': '[= \$m [?for-map [in \$x \$rs] [where [< \$x.b 20]] [yield-map (\$x.a, \$x.c, \$x.b) \$x.v]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m (\$x.a, \$x.c, \$x.b)]]] [= \$w [* [\$map:get \$m (\$x.a, \$x.c, \$x.b)] 2.0e0]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fcs_eval(prog, true)
			before := g_fl_ckey_scans
			fused := fcs_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('[err '), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fl_ckey_scans > before, '${name} on ${workers}: no compound key was read from its image'
		}
	}
}

fn test_a_tuple_key_of_another_shape_keeps_the_node_reading() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ckey-other-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fcs_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float]}]]]\n"
	cases := {
		// tuples mixing an int and a text beside two-int tuples: a two-int probe never finds the text ones
		'mixed':  '[= \$m [?for-map [in \$x \$rs] [yield-map [?if [< \$x.b 5] [then (\$x.a, [\$string \$x.b])] [else (\$x.a, \$x.b)]] \$x.v]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m (\$x.a, \$x.b)]]] [= \$w [\$map:get \$m (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]'
		// a bigint member
		'bigint': '[= \$m [?for-map [in \$x \$rs] [yield-map (\$x.a, [?if [= \$x.b 7] [then 123456789012345678901234567890] [else \$x.b]]) \$x.v]]]
			[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m (\$x.a, \$x.b)]]] [= \$w [\$map:get \$m (\$x.a, \$x.b)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fcs_eval(prog, true)
			fused := fcs_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('[err '), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		}
	}
}
