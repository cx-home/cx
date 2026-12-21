module code

import os

// fused_key_kept_test.v — cx-core-code#309 (cx pivots TPC-H q18, cx build --native): a grouping
// whose [where] after the group-by keeps few of its groups,
//
//   [= $big [?to-map [?for [in $l $li] [= $q $l.l_quantity] [group-by $l.l_orderkey]
//             [where [> [$sum $group/q] 300]] [yield ($key, [$sum $group/q])]]]]
//
// answers one pair a kept group (57 of q18's 1.5 million orders). The pairs' key cells were made
// for EVERY group first — each group's first row gathered and a node pushed for its key, 1.5
// million of them on the caller — and the kept groups' then read out of that array: at SF1 on
// box-p (cell box-p-cea28, core b5fa5153, 1 ms samples) 10 of $big's 25 ms (the pushes 6, the
// array 2, the gather 2). The keys are gathered for the answer's groups alone, in the answer's
// order (g_fa_keys_kept): the groups a [where] or a [limit] after the group-by dropped are not
// read. The answers stay the walker's bytes on 1 and 4 workers: q18's map and its reader, a
// sequence a group, an [order-by] with a [limit], a tuple key's parts, a text key, every group
// kept, none kept.

fn fkk_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,k,t,w,v'
	mut x := u64(309047)
	words := ['a', 'ab', 'abc', 'abd', 'b', 'ba', 'B', 'abcd', 'c', 'ab ']
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${i + 1},${r[0] % 40000 + 1},${r[1] % 5 + 1},${words[r[2] % 10]},${r[1] % 50 + 1}.${r[2] % 4 * 25:02}'
	}
	return sb.join('\n') + '\n'
}

fn fkk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fkk_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], k: [cast \$r.k :int], t: [cast \$r.t :int], w: \$r.w, v: [cast \$r.v :float]}]]]\n"
}

fn test_a_groupings_key_cells_are_made_for_the_groups_it_answers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-key-kept-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_keys_kept_off = false
		g_fa_flt_map_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 40,000 groups of about five rows each
	os.write_file(p, fkk_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fkk_head(p)
	// [0] the program; [1] 'kept': the keys are gathered for the answer's groups alone, 'whole':
	// every group is in the answer
	progs := {
		// q18: a float sum's [where] keeps few groups; the map read by a later pass. Its map is the
		// lazy map of fused_agg_flt_map.v, which makes no key cell at all ('lazy'); with that off
		// ('kept-eager') the eager map's key cells are made for the kept groups alone
		'q18':   ['[?let [= \$big [?to-map [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [where [> [\$sum \$group/q] 330]] [yield (\$key, [\$sum \$group/q])]]]] ([\$count \$big], [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$big \$x.k]]] [where [< \$x.id 20000]] [yield {id: \$x.id, s: [\$map:get \$big \$x.k]}]]])]', 'lazy']
		'q18e':  ['[?let [= \$big [?to-map [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [where [> [\$sum \$group/q] 330]] [yield (\$key, [\$sum \$group/q])]]]] ([\$count \$big], [?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$big \$x.k]]] [where [< \$x.id 20000]] [yield {id: \$x.id, s: [\$map:get \$big \$x.k]}]]])]', 'kept-eager']
		// a sequence a group
		'seq':   ['[?to-array [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [where [> \$count 13]] [order-by \$key] [yield (\$key, [\$sum \$group/q], \$count)]]]', 'kept']
		// the first groups of an order
		'limit': ['[?to-array [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [order-by \$count desc \$key] [limit 12] [yield (\$key, \$count, [\$sum \$group/q])]]]', 'kept']
		// a tuple key's parts
		'tuple': ['[?to-array [?for [in \$l \$o] [= \$q \$l.v] [group-by (\$l.k, \$l.t)] [where [> [\$sum \$group/q] 185]] [order-by \$key] [yield ([\$nth \$key 1], [\$nth \$key 2], [\$sum \$group/q])]]]', '']
		// a text key
		'text':  ['[?to-array [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.w] [where [> \$count 20050]] [order-by \$key] [yield (\$key, \$count, [\$sum \$group/q])]]]', '']
		// an int the kernels fold (its own table)
		'int':   ['[?let [= \$big [?to-map [?for [in \$l \$o] [= \$q \$l.t] [group-by \$l.k] [where [> [\$sum \$group/q] 45]] [yield (\$key, [\$sum \$group/q])]]]] ([\$count \$big], [\$sum [?for [in \$x \$o] [where [\$present [\$map:get \$big \$x.k]]] [yield [\$map:get \$big \$x.k]]]])]', '']
		// every group kept
		'all':   ['[?let [= \$big [?to-map [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [yield (\$key, [\$sum \$group/q])]]]] ([\$count \$big], [\$map:get \$big 17], [\$map:get \$big 39999])]', 'whole']
		// none kept
		'none':  ['[\$count [?to-map [?for [in \$l \$o] [= \$q \$l.v] [group-by \$l.k] [where [> [\$sum \$group/q] 100000]] [yield (\$key, [\$sum \$group/q])]]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fkk_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		g_fa_flt_map_off = q[1] == 'kept-eager'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fa_keys_kept
			fmaps := g_fa_flt_maps
			fused := fkk_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] in ['kept', 'kept-eager'] {
				assert g_fa_keys_kept > before, '${name} on ${workers}: every group\'s key cell was made (lazy float maps +${g_fa_flt_maps - fmaps})'
			} else if q[1] == 'lazy' {
				assert g_fa_flt_maps > fmaps && g_fa_keys_kept == before, '${name} on ${workers}: the map was not the lazy float map (lazy float maps +${g_fa_flt_maps - fmaps}, keys kept +${g_fa_keys_kept - before})'
			} else if q[1] == 'whole' {
				assert g_fa_keys_kept == before, '${name} on ${workers}: the keys of a whole answer were gathered as a kept one\'s'
			}
		}
		// the switch: every group's key, the same bytes
		g_fa_keys_kept_off = true
		g_fused_workers = 4
		before := g_fa_keys_kept
		fused := fkk_eval(prog, false)
		g_fa_keys_kept_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fa_keys_kept == before, '${name} off: the keys were gathered for the kept groups alone'
		g_fa_flt_map_off = false
	}
}
