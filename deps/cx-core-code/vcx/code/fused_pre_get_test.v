module code

import os

// fused_pre_get_test.v — cx-core-code#309 (cx pivots TPC-H q07, cx build --native): the walker's
// [$map:get M K] of a LAZY map the fused passes made with its lookup table beside it (fl_pre_put)
// answers an int key the table holds from the table (fl_pre_get) — the entry's value: the int, the
// float, or the text's node — and makes no entry. q07's grouping
//
//   [= $sn [$map:get $supn $l.l_suppkey]] [= $cn [$map:get $ordn $l.l_orderkey]] …
//   [group-by ($sn, $cn, [$str:slice $l.l_shipdate 1 4])]
//
// is grouped by the kernels and yielded by the walker, which binds $sn and $cn again for each of
// its four groups' first rows: those eight reads made every entry of $supn and $ordn (1.5 million
// order keys, each value a lookup read again) and the maps' indexes — FmLazy.lazy_entries 9 of the
// caller's 16 serial ms at SF1 on box-p (cell box-p-cea23, 1 ms samples). A key the table does not
// hold, a key of another kind and every other read go to the entries as before. The answers stay
// the walker's bytes on 1 and 4 workers.

fn fpg_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,p,t,v,s'
	mut x := u64(309044)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		ck := (r[0] % 10000) / 2 * 3 + 1 + r[0] % 2
		sb << '${i + 1},${ck},${r[1] % 9000 + 100},${i64(r[2] % 7) - 3},${r[1] % 1000}.25,s${r[2] % 5}'
	}
	return sb.join('\n') + '\n'
}

fn fpg_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_the_walkers_map_get_of_a_lazy_map_reads_its_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pre-get-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fpg_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], p: [cast \$r.p :int], t: [cast \$r.t :int], v: [cast \$r.v :float], s: \$r.s}]]]\n      [= \$m0 [?for-map [in \$x \$o] [yield-map \$x.ok \$x.s]]]\n"
	// [0] the map, [1] 'fm': a [?for-map]'s lazy map (g_fm_lazy_entries counts its entries made)
	maps := {
		'int':     ['[= \$m [?for-map [in \$x \$o] [yield-map \$x.ok \$x.t]]]', 'fm']
		'float':   ['[= \$m [?for-map [in \$x \$o] [yield-map \$x.ok \$x.v]]]', 'fm']
		'text':    ['[= \$m [?for-map [in \$x \$o] [yield-map \$x.ok \$x.s]]]', 'fm']
		// q07's $supn / $ordn: the value a lookup of a text
		'kernel':  ['[= \$m [?for-map [in \$x \$o] [yield-map \$x.ok [\$map:get \$m0 \$x.ok]]]]', 'fm']
		// a grouping's [?to-map]: the key and an int the kernels fold
		'grouped': ['[= \$m [?to-map [?for [in \$x \$o] [group-by \$x.ok] [yield (\$key, \$count)]]]]', '']
	}
	// [0] the read, [1] 'hit': every key read is one the table holds
	reads := {
		'hit':   ['[?to-array [?for [in \$k [1, 2, 3, 500, 59999, 60000]] [yield [\$map:get \$m \$k]]]]', 'hit']
		// q07: the walker binds the lookup again for each group's first row
		'q07':   ['[?to-array [?for [in \$x \$o] [where [> \$x.p 4000]] [= \$a [\$map:get \$m \$x.ok]] [group-by (\$x.t, [\$str:slice \$x.s 1 2])] [order-by \$key] [yield {t: [\$nth \$key 1], n: \$count}]]]', '']
		// a key the map does not hold, then one it holds; a key of another kind
		'miss':  ['[?to-array [?for [in \$k [0, 70000, 7]] [yield (\$k, [\$present [\$map:get \$m \$k]])]]]', '']
		'kind':  ['[\$present [\$map:get \$m "7"]]', '']
		// a table read, then a read that needs the entries
		'after': ['([\$map:get \$m 7], [\$count [\$map:values \$m]], [\$map:get \$m 8])', '']
	}
	for name, mp in maps {
		for rname, rd in reads {
			prog := head + '      ' + mp[0] + '\n  ' + rd[0] + ']'
			walk := fpg_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name} ${rname}: ${walk.limit(200)}'
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fl_pre_gets
				made := g_fm_lazy_entries
				fused := fpg_eval(prog, false)
				assert walk == fused, '${name} ${rname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if rd[1] == 'hit' {
					assert g_fl_pre_gets > before, '${name} ${rname} on ${workers}: no read was answered from the table'
					if mp[1] == 'fm' && name != 'kernel' {
						assert g_fm_lazy_entries == made, '${name} ${rname} on ${workers}: the lazy map\'s entries were made'
					}
				}
			}
			// the switch: the entries, the same bytes
			g_fl_pre_get_off = true
			g_fused_workers = 4
			before := g_fl_pre_gets
			off := fpg_eval(prog, false)
			g_fl_pre_get_off = false
			assert walk == off, '${name} ${rname} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fl_pre_gets == before, '${name} ${rname} off: a read was answered from the table'
		}
	}
}

// cx-core-code#309 piece 86 (pre_get_miss): a grouping's [?to-map] keeps a table of every key it
// holds (fa_int_to_map, fa_flt_to_map), so the walker's [$map:get M K] of an int K that table
// does not hold is the map's absence — answered from the table with no entry made. TPC-H q13's
// $ans binds [?else [$map:get $per $c.c_custkey] 0] again for each group's first row (fused_list's
// representatives): the group of 0 is a customer with no order, a key $per does not hold, and
// that one read made every entry of $per (~100,000) — cx.MapLazy_built 17 of the caller's ~27
// samples of $ans in q13's query window (cell box-p-cea34, cx build --native, box-p arm64). The
// walker's bytes on 1 and 4 workers, the miss read on and off (g_fl_pre_miss_off); g_fl_pre_misses
// counts the absences answered from a table, and not off.
fn test_a_grouped_maps_missing_key_reads_absent_from_its_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pre-miss-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_pre_miss_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fpg_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], p: [cast \$r.p :int], t: [cast \$r.t :int], v: [cast \$r.v :float], s: \$r.s}]]]\n"
	// about half the keys held: the rows a [where] keeps, grouped
	maps := {
		'count': '[= \$m [?to-map [?for [in \$x \$o] [where [> \$x.p 4500]] [group-by \$x.ck] [yield (\$key, \$count)]]]]'
		'sum':   '[= \$m [?to-map [?for [in \$x \$o] [where [> \$x.p 4500]] [group-by \$x.ck] [yield (\$key, [\$sum \$group/v])]]]]'
		'dense': '[= \$m [?to-map [?for [in \$x \$o] [where [> \$x.p 4500]] [group-by \$x.ok] [yield (\$key, \$count)]]]]'
	}
	reads := {
		// q13's $ans: the lookup's DEFAULT for a key the map does not hold, grouped by it
		'q13':     '[?to-array [?for [in \$x \$o] [= \$n [?else [\$map:get \$m \$x.ok] 0]] [group-by \$n] [order-by \$count desc \$key desc] [yield {c: \$key, d: \$count}]]]'
		'miss':    '[?to-array [?for [in \$k [0, 70000, -3, 7, 8, 1, 2]] [yield (\$k, [\$present [\$map:get \$m \$k]], [?else [\$map:get \$m \$k] 0])]]]'
		'kind':    '([\$present [\$map:get \$m "7"]], [\$present [\$map:get \$m 7.0]])'
		'entries': '([\$present [\$map:get \$m 0]], [\$count [\$map:keys \$m]], [\$present [\$map:get \$m 0]])'
	}
	for mname, mp in maps {
		for rname, rd in reads {
			prog := head + '      ' + mp + '\n  ' + rd + ']'
			walk := fpg_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${mname} ${rname}: ${walk.limit(200)}'
			for off in [false, true] {
				g_fl_pre_miss_off = off
				for workers in [1, 4] {
					g_fused_workers = workers
					before := g_fl_pre_misses
					fused := fpg_eval(prog, false)
					assert walk == fused, '${mname} ${rname} on ${workers} miss off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
					if off {
						assert g_fl_pre_misses == before, '${mname} ${rname} on ${workers}: miss off, yet an absence was read from the table'
					} else if rname in ['q13', 'miss', 'entries'] && mname != 'sum' {
						// the counts' maps (q13's \$per) keep a table of every key; a float sum's
						// map may be another pass's (its answers are the walker's all the same)
						assert g_fl_pre_misses > before, '${mname} ${rname} on ${workers}: no absence was read from the table'
					}
				}
			}
		}
	}
}
