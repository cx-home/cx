module code

import os

// fused_record_field_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a lookup of a field
// of a map's record values ([= $p [$map:get $parts $x.k]] then $p.brand, $p.size — TPC-H q16's brand,
// type and size of a part) reads each record's field by its shape position (Node.map_get on a
// shaped record) when the kernels make the field's table, not through an entry view materialized
// per record — each answer as the walker's.
//
// TPC-H q16 at SF0.1: the entry views (ShapedMap.materialized) were a fifth of its grouping's
// samples; q16 1.13x pandas at SF1 on box-1.

fn frf_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,b,t,s'
	mut x := u64(272163)
	brands := ['Brand#11', 'Brand#12', 'Brand#23', 'Brand#45', 'Brand#5']
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${brands[int(r % 5)]},T${(r >> 9) % 30},${(r >> 17) % 50}'
	}
	return sb.join('\n') + '\n'
}

fn frf_lines(rows int, keys int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'pk,sk'
	mut x := u64(272164)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % u64(keys)},${(r >> 11) % 400}'
	}
	return sb.join('\n') + '\n'
}

fn frf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_lookup_of_a_record_field_reads_it_by_the_records_shape() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-record-field-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	pp := os.join_path(dir, 'p.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(pp, frf_csv(6000)) or { panic(err) }
	os.write_file(pl, frf_lines(30000, 6000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$p0 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n      [= \$ps [?for [in \$r \$p0] [yield {k: [cast \$r.k :int], b: \$r.b, t: \$r.t, s: [cast \$r.s :int]}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$ls [?for [in \$r \$l0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int]}]]]\n"
	cases := {
		// q16: the record's text and int fields as the grouping's key parts, a distinct count
		'q16': '[= \$parts [?for-map [in \$p \$ps] [where [not [= \$p.b "Brand#45"]]] [yield-map \$p.k \$p]]]
			[?to-array [?for [in \$x \$ls] [where [\$present [\$map:get \$parts \$x.pk]]] [= \$p [\$map:get \$parts \$x.pk]] [= \$s \$x.sk]
				[group-by (\$p.b, \$p.t, \$p.s)] [= \$n [\$count [\$distinct \$group/s]]]
				[order-by \$n desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]] [yield {b: [\$nth \$key 1], t: [\$nth \$key 2], s: [\$nth \$key 3], n: \$n}]]]'
		// an int field summed
		'sum': '[= \$parts [?for-map [in \$p \$ps] [yield-map \$p.k \$p]]]
			[?to-array [?for [in \$x \$ls] [where [\$present [\$map:get \$parts \$x.pk]]] [= \$p [\$map:get \$parts \$x.pk]] [= \$v \$p.s]
				[group-by [\$map:get \$parts \$x.pk].b] [order-by \$key] [yield {b: \$key, v: [\$sum \$group/v]}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := frf_eval(prog, true)
			before := g_fl_shaped_fields
			before_rec := g_fm_rec_tables
			fused := frf_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('[err '), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			// cx-core-code#163: a record map's field tables are made from the list's columns
			// (fm_rec_table, fused_rec_field_test.v), no entry's field read at all
			assert g_fl_shaped_fields > before || g_fm_rec_tables > before_rec, '${name} on ${workers}: no record field was read by its shape or from its column'
		}
	}
}
