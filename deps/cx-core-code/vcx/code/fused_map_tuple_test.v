module code

import os

// fused_map_tuple_test.v — cx-core-code#309 (cx pivots TPC-H q09, cx build --native): a
// [?for-map] whose key is a tuple of int fields and whose value is an int or float column's cell
// (or a kernel's int or float value) is a LAZY map with its lookup table beside it, made from the
// columns (fm_tuple_lookup_of). q09's
//
//   [= $cost [?for-map [in $x $partsupp] [where [$present [$map:get $green $x.ps_partkey]]]
//              [yield-map ($x.ps_partkey, $x.ps_suppkey) $x.ps_supplycost]]]
//
// made one canonical key image and one entry a kept row on the caller's thread (fm_entries 15 of
// the caller's 85 ms at SF1 on box-p, cell box-p-cea20, core 89f9c532, 1 ms samples), checked the
// tuples distinct in a table of its own, and the grouping's [$map:get $cost ($l.l_partkey,
// $l.l_suppkey)] then read every image back into ints for its table (fused_ckey_scan_test.v).
// Now the kept rows' tuples are placed once, in the table the kernels read; a tuple twice is found
// there (the walker's CXERMAP-DUPKEY); a read that needs the entries ([$map:values]; [$count]'s
// is the entry count alone) makes them then. The answers stay the
// walker's bytes on 1 and 4 workers: a float and an int value, a kernel value, two and three
// ints with negatives, every row and the rows a [where] keeps, a tuple the map does not hold, a
// text value (the entries, as before) and a tuple twice.

fn fmt_csv(rows int, dup bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v,n,t'
	mut x := u64(309028)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		a := if dup && i == rows - 5 { 3 } else { i }
		b := if dup && (i == rows - 5 || i == 3) { 7 } else { int(r % 50) }
		sb << '${a},${b},${i64(r % 7) - 3},${r % 1000}.5,${r % 91},t${r % 13}'
	}
	return sb.join('\n') + '\n'
}

fn fmt_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fmt_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float], n: [cast \$r.n :int], t: \$r.t}]]]\n      [= \$byn [?for-map [in \$x \$rs] [yield-map \$x.a \$x.n]]]\n"
}

fn test_a_tuple_keyed_for_map_is_a_lazy_map_with_its_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-tuple-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fmt_csv(40000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fmt_head(p)
	// the map, then the read; `tab`: the read takes the table and needs no entry
	maps := {
		// q09: two ints to a float, the rows a [where] keeps
		'two':    '[= \$m [?for-map [in \$x \$rs] [where [< \$x.b 10]] [yield-map (\$x.a, \$x.b) \$x.v]]]'
		// three ints, a negative member, every row, an int value
		'three':  '[= \$m [?for-map [in \$x \$rs] [yield-map (\$x.a, \$x.c, \$x.b) \$x.n]]]'
		// a kernel's value: a lookup of an int
		'kernel': '[= \$m [?for-map [in \$x \$rs] [where [> \$x.b 4]] [yield-map (\$x.a, \$x.b) [\$map:get \$byn \$x.a]]]]'
	}
	keys := {
		'two':    '(\$x.a, \$x.b)'
		'three':  '(\$x.a, \$x.c, \$x.b)'
		'kernel': '(\$x.a, \$x.b)'
	}
	for name, mp in maps {
		k := keys[name]
		reads := {
			// q09: the lookup under arithmetic in a binding, the kept rows the tuples the map holds
			'arith': '[?to-array [?for [in \$x \$rs] [where [< \$x.b 10]] [where [> \$x.b 4]] [= \$w [* [\$map:get \$m ${k}] \$x.v]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w], n: \$count}]]]'
			// a tuple the map does not hold under a binding: the walker's absence
			'miss':  '[?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$m (\$x.b, \$x.a)]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]'
			'count': '[\$count \$m]'
			// a read that needs the entries
			'vals':  '[\$count [\$map:values \$m]]'
		}
		for rname, rd in reads {
			prog := head + '      ' + mp + '\n  ' + rd + ']'
			walk := fmt_eval(prog, true)
			if rname != 'miss' {
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name} ${rname}: ${walk.limit(200)}'
			}
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fm_tuple_maps
				scans := g_fl_ckey_scans
				fused := fmt_eval(prog, false)
				assert walk == fused, '${name} ${rname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fm_tuple_maps > before, '${name} ${rname} on ${workers}: the map was not made with its table'
				if rname == 'arith' {
					assert g_fl_ckey_scans == scans, '${name} ${rname} on ${workers}: ${g_fl_ckey_scans - scans} keys were read back from their images'
				}
			}
		}
	}
}

fn test_a_text_value_and_a_tuple_twice_stay_the_entries_and_the_walkers_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-tuple-dup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fmt_csv(40000, false)) or { panic(err) }
	pd := os.join_path(dir, 'd.csv')
	os.write_file(pd, fmt_csv(40000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// a text value: the table holds ints and floats only — the entries answer, as before
	text := fmt_head(p) + '      [= \$m [?for-map [in \$x \$rs] [yield-map (\$x.a, \$x.b) \$x.t]]]\n' +
		'  [?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$m (\$x.a, \$x.b)]] [group-by \$w] [order-by \$key] [yield {t: \$key, n: \$count}]]]]'
	// (3, 7) twice: rows 3 and 39,995
	dup := fmt_head(pd) + '      [= \$m [?for-map [in \$x \$rs] [yield-map (\$x.a, \$x.b) \$x.v]]]\n  [\$count \$m]]'
	wt := fmt_eval(text, true)
	wd := fmt_eval(dup, true)
	assert !wt.starts_with('ERR ') && !wt.contains('CXER'), 'text: ${wt.limit(200)}'
	assert wd.contains('CXERMAP-DUPKEY'), 'dup: the walker did not refuse the tuple: ${wd.limit(200)}'
	for workers in [1, 4] {
		g_fused_workers = workers
		before := g_fm_tuple_maps
		ft := fmt_eval(text, false)
		fd := fmt_eval(dup, false)
		assert wt == ft, 'text on ${workers}: the fused answer ${ft.limit(160)} differs from the walker\'s ${wt.limit(160)}'
		assert wd == fd, 'dup on ${workers}: the fused answer ${fd.limit(160)} differs from the walker\'s ${wd.limit(160)}'
		assert g_fm_tuple_maps == before, 'on ${workers}: a table was kept for a text value or a refused map'
	}
}
