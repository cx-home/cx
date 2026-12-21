module code

import os

// fused_rec_novalue_test.v — cx-core-code#309 piece 135 (rec_novalue): a lookup of a whole record
// in a record map the fused map pass built refuses at once, its entries unmade.
//
// TPC-H q16's [= $p [$map:get $parts $x.ps_partkey]] reads a record of $parts (a [?for-map …
// [yield-map $p.p_partkey $p]] over 30,000 parts); its fields ($p.p_brand, …) are each a table
// made from the list's columns (fm_rec_table). The lookup of the record itself went to
// fl_lookup_table, which read the map's entries — every record made as a node (MapLazy_built,
// fm_entries, Column_struct_row) — to find that a record is no value a table holds: 59 of q16's
// 283 caller samples (box-1 arm64, cx build --native, prof-cea70). A record map's lookup with no
// field now answers none before its entries are read, as it answered after.

fn frn_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_record_lookup_refuses_before_the_entries_are_made() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rec-novalue-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_rec_novalue_off = false
	}
	pp := os.join_path(dir, 'p.csv')
	ps := os.join_path(dir, 's.csv')
	mut a := ['k,b,t,z']
	for i in 0 .. 30000 {
		a << '${i + 1},B${i % 5},T${i % 13},${i % 50}'
	}
	os.write_file(pp, a.join('\n') + '\n') or { panic(err) }
	mut b := ['pk,sk']
	mut x := u64(309135)
	for _ in 0 .. 200000 {
		x = x * 6364136223846793005 + 1442695040888963407
		b << '${(x >> 33) % 40000},${(x >> 20) % 1000}'
	}
	os.write_file(ps, b.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$p0 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n" +
		'      [= \$part [?for [in \$r \$p0] [yield {k: [cast \$r.k :int], b: \$r.b, t: \$r.t, z: [cast \$r.z :int]}]]]\n' +
		"      [= \$s0 [\$csv:rows [\$io:open '${ps}' \"r\"]]]\n" +
		'      [= \$ps [?for [in \$r \$s0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int]}]]]\n' +
		'      [= \$parts [?for-map [in \$q \$part] [where [not [= \$q.b "B3"]]] [where [< \$q.z 40]] [yield-map \$q.k \$q]]]\n'
	// q16's shape: the record's presence, the record bound, its fields grouped and a distinct count
	prog := head + '  [?to-array [?for [in \$y \$ps] [where [\$present [\$map:get \$parts \$y.pk]]] [= \$p [\$map:get \$parts \$y.pk]] [= \$s \$y.sk] [group-by (\$p.b, \$p.t, \$p.z)] [= \$n [\$count [\$distinct \$group/s]]] [order-by \$n desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]] [yield {b: [\$nth \$key 1], t: [\$nth \$key 2], z: [\$nth \$key 3], n: \$n}]]]]'
	walk := frn_eval(prog, true)
	assert !walk.starts_with('ERR ') && !walk.contains('CXER'), walk.limit(200)
	mut seen := u64(0)
	for workers in [1, 2, 4, 7] {
		g_fused_workers = workers
		before := g_fl_rec_novalue
		fused := frn_eval(prog, false)
		assert walk == fused, 'on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		got := g_fl_rec_novalue - before
		assert got > 0, 'on ${workers}: the record lookup read the map\'s entries'
		seen += got
		g_fl_rec_novalue_off = true
		b2 := g_fl_rec_novalue
		off := frn_eval(prog, false)
		g_fl_rec_novalue_off = false
		assert off == fused, 'on ${workers}: the answers differ with the switch'
		assert g_fl_rec_novalue == b2, 'on ${workers}: the switch did not hold'
	}
	assert seen > 0
}
