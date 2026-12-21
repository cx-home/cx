module code

import os

// fused_flt_map_test.v — cx-core-code#309 (cx pivots TPC-H q02, cx build --native): a [?to-map] of a
// grouping by one int field whose pairs are ($key, a float the kernels fold),
//
//   [= $least [?to-map [?for [in $x $offers] [= $c $x.ps_supplycost] [group-by $x.ps_partkey]
//               [yield ($key, [$min $group/c])]]]]
//
// is answered as a lazy map with its lookup table kept beside it (fa_flt_to_map, g_fa_flt_maps) —
// what fa_int_to_map answers for an int fold. It was built entry by entry — a key node and a float
// node a group, pushed, then the map's own index — and read back into a table by the kernel that
// reads it next: at SF1 on box-p (cell box-p-cea24, core 701dc5b7, 1 ms samples) 5 of q02's 10 ms
// were $least's, on the caller. The answers stay the walker's bytes on 1 and 4 workers: q02's map
// read by a comparison, a sum and a max read by a probe and a walker's [$map:get], the whole map's
// keys and values, a [where] after the group-by (q18's $big), a mean, a text key, no group.

fn ffm_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,k,k2,t,w,v'
	mut x := u64(309049)
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ']
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${i + 1},${r[0] % 40000 + 1},${r[1] % 90000 + 1},${r[1] % 5 + 1},${words[r[2] % 10]},${r[2] % 1000 + 1}.${r[1] % 100:02}'
	}
	return sb.join('\n') + '\n'
}

fn ffm_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn ffm_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], k: [cast \$r.k :int], k2: [cast \$r.k2 :int], t: [cast \$r.t :int], w: \$r.w, v: [cast \$r.v :float]}]]]\n"
}

fn test_a_to_map_of_a_float_fold_is_a_lazy_map_with_its_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-flt-map-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_flt_map_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, ffm_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := ffm_head(p)
	// [0] the program; [1] 'flt': the map is answered with its float table
	progs := {
		// q02: each key's least value, then the rows that hold it
		'q02':   ['[?let [= \$least [?to-map [?for [in \$x \$o] [= \$c \$x.v] [group-by \$x.k] [yield (\$key, [\$min \$group/c])]]]] ([\$count \$least], [?to-array [?for [in \$x \$o] [where [= \$x.v [\$map:get \$least \$x.k]]] [where [< \$x.id 400]] [yield {id: \$x.id, v: \$x.v}]]])]', 'flt']
		// a sum read by a probe and a kernel's lookup (keys the map holds and does not), and by the walker
		'sum':   ['[?let [= \$m [?to-map [?for [in \$x \$o] [= \$c \$x.v] [group-by \$x.k] [yield (\$key, [\$sum \$group/c])]]]] ([\$map:get \$m 17], [\$map:get \$m 40000], [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$m \$x.k2]]] [where [< \$x.id 300]] [yield {id: \$x.id, s: [\$map:get \$m \$x.k2]}]]])]', 'flt']
		// a max; the whole map read: its keys and its values
		'max':   ['[?let [= \$m [?to-map [?for [in \$x \$o] [= \$c \$x.v] [group-by \$x.k] [yield (\$key, [\$max \$group/c])]]]] ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m 5])]', 'flt']
		// q18: a [where] after the group-by keeps few groups
		'q18':   ['[?let [= \$big [?to-map [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [where [> [\$sum \$group/q] 6500]] [yield (\$key, [\$sum \$group/q])]]]] ([\$count \$big], [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$big \$x.k]]] [where [< \$x.id 20000]] [yield {id: \$x.id, s: [\$map:get \$big \$x.k]}]]])]', 'flt']
		// a mean: the eager map
		'mean':  ['[?let [= \$m [?to-map [?for [in \$x \$o] [= \$c \$x.v] [group-by \$x.k] [yield (\$key, [\$avg \$group/c])]]]] ([\$count \$m], [\$map:get \$m 17])]', '']
		// a text key
		'text':  ['[?let [= \$m [?to-map [?for [in \$x \$o] [= \$c \$x.v] [group-by \$x.w] [yield (\$key, [\$min \$group/c])]]]] ([\$count \$m], [\$map:get \$m "abd"])]', '']
		// no group
		'none':  ['[\$count [?to-map [?for [in \$x \$o] [where [> \$x.id 900000]] [= \$c \$x.v] [group-by \$x.k] [yield (\$key, [\$min \$group/c])]]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := ffm_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fa_flt_maps
			fused := ffm_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'flt' {
				assert g_fa_flt_maps > before, '${name} on ${workers}: the map was built entry by entry'
			}
		}
		// the switch: the eager map, the same bytes
		g_fa_flt_map_off = true
		g_fused_workers = 4
		before := g_fa_flt_maps
		fused := ffm_eval(prog, false)
		g_fa_flt_map_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fa_flt_maps == before, '${name} off: the map was answered with a table'
	}
}
