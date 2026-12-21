module code

import os

// fused_agg_tuple_map_test.v — cx-core-code#309 (cx pivots TPC-H q20, cx build --native): a
// [?to-map] of a grouping by a tuple of int fields whose pairs are ($key, X), X an int or a float
// the aggregate kernels fold, is answered by those kernels as a LAZY map with its lookup table
// beside it (fa_tuple_to_map). q20's
//
//   [= $shipped [?to-map [?for [in $l $li] [where …] [= $q $l.l_quantity]
//                 [group-by ($l.l_partkey, $l.l_suppkey)] [yield ($key, [$sum $group/q])]]]]
//
// left the kernels at its yield ($key a sequence they did not make): the grouped pass found the
// groups and the walker then yielded one sequence a group, [?to-map] made one canonical key image
// and one entry a group with the map's index, and the next grouping's [$map:get $shipped
// ($x.ps_partkey, $x.ps_suppkey)] read every image back into ints for its table (8 of the caller's
// 22 query ms at SF1 on box-p, cell box-p-cea22, 1 ms samples). Now the groups' tuples are placed
// once, in the table the kernels read (fl_lookup_hash, nk ints a slot); a read that needs the
// entries makes them then, each the entry [?to-map] builds. The answers stay the walker's bytes
// on 1 and 4 workers: a float sum under [where]s, a count of every row, three parts with a
// negative member and an int sum; the whole map, a probe, a binding, one key, the count and the
// values. A text part, a grouping outside [?to-map], a second item that is no fold and a one-part
// tuple stay as they were.

fn ftm_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'a,b,c,v,n,t'
	mut x := u64(309040)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i},${int(r % 50)},${i64(r % 7) - 3},${r % 1000}.5,${r % 91},t${r % 13}'
	}
	return sb.join('\n') + '\n'
}

fn ftm_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn ftm_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {a: [cast \$r.a :int], b: [cast \$r.b :int], c: [cast \$r.c :int], v: [cast \$r.v :float], n: [cast \$r.n :int], t: \$r.t}]]]\n"
}

fn test_a_tuple_keyed_grouped_to_map_is_a_lazy_map_with_its_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-tuple-map-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, ftm_csv(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := ftm_head(p)
	maps := {
		// q20's $shipped: two ints the key, a float summed, the rows a [where] keeps
		'sumf':  '[= \$m [?to-map [?for [in \$x \$rs] [where [< \$x.b 10]] [= \$q \$x.v] [group-by (\$x.c, \$x.b)] [yield (\$key, [\$sum \$group/q])]]]]'
		// every row, the count
		'cnt':   '[= \$m [?to-map [?for [in \$x \$rs] [group-by (\$x.n, \$x.b)] [yield (\$key, \$count)]]]]'
		// three parts, a negative member, an int summed
		'three': '[= \$m [?to-map [?for [in \$x \$rs] [= \$q \$x.n] [group-by (\$x.c, \$x.b, \$x.n)] [yield (\$key, [\$sum \$group/q])]]]]'
	}
	keys := {
		'sumf':  '(\$x.c, \$x.b)'
		'cnt':   '(\$x.n, \$x.b)'
		'three': '(\$x.c, \$x.b, \$x.n)'
	}
	one := {
		'sumf':  '(0, 3)'
		'cnt':   '(5, 3)'
		'three': '(2, 3, 5)'
	}
	for name, mp in maps {
		k := keys[name]
		reads := {
			// the whole map: every entry's key image and value, in the groups' order
			'whole': '\$m'
			// q20's $holders: the probe and the lookup under arithmetic in a [where]
			'probe': '[?to-array [?for [in \$x \$rs] [where [\$present [\$map:get \$m ${k}]]] [where [> \$x.v [* 0.5e0 [\$map:get \$m ${k}]]]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, n: \$count}]]]'
			// the lookup as a binding (sumf: a row past the [where] reads a tuple the map does not hold)
			'bind':  '[?to-array [?for [in \$x \$rs] [= \$w [\$map:get \$m ${k}]] [group-by \$x.c] [order-by \$key] [yield {c: \$key, s: [\$sum \$group/w]}]]]'
			// one key, read by the walker: the entries and the map's index
			'get':   '[\$map:get \$m ${one[name]}]'
			'count': '[\$count \$m]'
			'vals':  '[\$count [\$map:values \$m]]'
		}
		for rname, rd in reads {
			prog := head + '      ' + mp + '\n  ' + rd + ']'
			walk := ftm_eval(prog, true)
			if rname in ['probe', 'count', 'vals'] {
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name} ${rname}: ${walk.limit(200)}'
			}
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fa_tuple_maps
				scans := g_fl_ckey_scans
				fused := ftm_eval(prog, false)
				assert walk == fused, '${name} ${rname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fa_tuple_maps > before, '${name} ${rname} on ${workers}: the map was not made with its table'
				if rname == 'probe' || rname == 'bind' {
					assert g_fl_ckey_scans == scans, '${name} ${rname} on ${workers}: ${g_fl_ckey_scans - scans} keys were read back from their images'
				}
			}
			// the switch: the pairs a group and the entries, the same bytes
			g_fa_tuple_map_off = true
			g_fused_workers = 4
			before := g_fa_tuple_maps
			off := ftm_eval(prog, false)
			g_fa_tuple_map_off = false
			assert walk == off, '${name} ${rname} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fa_tuple_maps == before, '${name} ${rname} off: a table was made'
		}
	}
}

fn test_other_tuple_groupings_stay_as_they_were() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-tuple-map-not-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, ftm_csv(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := ftm_head(p)
	progs := {
		// a text part: its tuple is no tuple of ints
		'text':   '[\$count [?to-map [?for [in \$x \$rs] [group-by (\$x.t, \$x.b)] [yield (\$key, \$count)]]]]'
		// the pairs outside a [?to-map]: sequences, as before
		'array':  '[?to-array [?for [in \$x \$rs] [where [< \$x.b 3]] [group-by (\$x.c, \$x.b)] [yield (\$key, \$count)]]]'
		// a second item that is no fold: a literal, a key part
		'true':   '[\$count [?to-map [?for [in \$x \$rs] [group-by (\$x.c, \$x.b)] [yield (\$key, true)]]]]'
		'part':   '[?to-map [?for [in \$x \$rs] [where [< \$x.b 3]] [group-by (\$x.c, \$x.b)] [yield (\$key, [\$nth \$key 1])]]]'
		// a tuple of one part
		'single': '[?to-map [?for [in \$x \$rs] [group-by (\$x.b)] [yield (\$key, \$count)]]]'
	}
	for name, q in progs {
		prog := head + '  ' + q + ']'
		walk := ftm_eval(prog, true)
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fa_tuple_maps
			fused := ftm_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fa_tuple_maps == before, '${name} on ${workers}: a tuple table was made'
		}
	}
	// a [where] after the grouping and an order: the kept groups in their order, whichever pass answers
	hv := head +
		'  [?to-map [?for [in \$x \$rs] [group-by (\$x.c, \$x.b)] [where [> \$count 110]] [order-by \$count desc \$key] [yield (\$key, \$count)]]]]'
	wh := ftm_eval(hv, true)
	for workers in [1, 4] {
		g_fused_workers = workers
		fh := ftm_eval(hv, false)
		assert wh == fh, 'having on ${workers}: the fused answer ${fh.limit(160)} differs from the walker\'s ${wh.limit(160)}'
	}
}
