module code

import os

// fused_agg_calc_par_test.v — cx-core-code#309 (cx pivots TPC-H q09 and q08, cx build --native): a
// grouping whose [where]s keep at most half the list gathers the kept rows and reads its computed
// bindings and key parts over them (fl_agg_filtered) — each gathered chunk's vectors are now read
// on the workers, a range of chunks a worker, and the caller's thread only joins them into the
// chunks' columns in chunk order. They were read chunk after chunk on the caller's thread: q09 at
// SF1 on box-p (cell box-p-cea22, core f4ba9937, 1 ms samples) spent 15 of the caller's 36 query ms
// there — the cost lookup of 320,000 kept lines and the float fold over it (fl_lookup_vec under
// fl_arith_flt under fl_agg_filtered). The answers stay the walker's bytes on 1 and 4 workers:
// float arithmetic, a lookup in it, key parts that are a text lookup and a slice, a kept row whose
// lookup misses (the grouped pass's, then the walker's absent).

fn fcp_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,fk,mk,rf,d,q,p,disc'
	mut x := u64(309035)
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// fk: a key every row's id answers; mk: one in eleven past the last id
		sb << '${i + 1},${r[0] % u64(rows) + 1},${r[1] % u64(rows + rows / 10) + 1},${['A', 'N', 'R'][r[2] % 3]},199${r[2] % 7 + 2}-${r[3] % 12 + 1:02}-${r[4] % 28 + 1:02},${r[1] % 50 + 1},${f64(r[4] % 1000000) / 100.0:.2f},0.0${r[0] % 10}'
	}
	return sb.join('\n') + '\n'
}

fn fcp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fcp_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], fk: [cast \$r.fk :int], mk: [cast \$r.mk :int], rf: \$r.rf, d: \$r.d, q: [cast \$r.q :float], p: [cast \$r.p :float], disc: [cast \$r.disc :float]}]]]\n" +
		'      [= \$cost [?for-map [in \$x \$li] [yield-map \$x.id \$x.disc]]]\n' +
		'      [= \$nm [?for-map [in \$x \$li] [yield-map \$x.id \$x.rf]]]\n'
}

fn test_a_filtered_groupings_computed_columns_are_read_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-calc-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_calc_par_off = false
		g_fa_sel_agg_off = false
	}
	// the gather's computed columns (cx-core-code#273 slice 2 reads a packed key's through the
	// selection, fused_sel_agg.v): this test reads the gather's
	g_fa_sel_agg_off = true
	p := os.join_path(dir, 'li.csv')
	// 300,000 rows; the [where] keeps the last three years of seven: two gathered chunks
	os.write_file(p, fcp_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fcp_head(p)
	w := '[where [>= \$l.d "1996-01-01"]]'
	// [0] the program, [1] 'par': on four workers the gathered chunks' vectors are read on them
	progs := {
		// q01's bindings over a selective [where]
		'calc': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [= \$dp [* \$l.p [- 1 \$l.disc]]] [= \$ch [* [* \$l.p [- 1 \$l.disc]] [+ 1 \$l.disc]]] [group-by \$l.rf] [order-by \$key] [yield {rf: \$key, sq: [\$sum \$group/qty], sd: [\$sum \$group/dp], sc: [\$sum \$group/ch], n: \$count}]]]', 'par']
		// q09: a lookup in the float fold, the key a text lookup and a slice
		'q09':  ['[?to-array [?for [in \$l \$li] ${w} [= \$amt [- [* \$l.p [- 1 \$l.disc]] [* [\$map:get \$cost \$l.fk] \$l.q]]] [group-by ([\$map:get \$nm \$l.fk], [\$str:slice \$l.d 1 4])] [order-by \$key] [yield {a: [\$nth \$key 1], y: [cast [\$nth \$key 2] :int], s: [\$sum \$group/amt], n: \$count}]]]', '']
		// the key part alone
		'key':  ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$nm \$l.fk]] [order-by \$key] [yield {a: \$key, sq: [\$sum \$group/qty], n: \$count}]]]', '']
		// a kept row whose lookup misses
		'miss': ['[?to-array [?for [in \$l \$li] ${w} [= \$amt [* [\$map:get \$cost \$l.mk] \$l.q]] [group-by \$l.rf] [order-by \$key] [yield {rf: \$key, s: [\$sum \$group/amt], n: \$count}]]]', '']
		'missk': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$nm \$l.mk]] [order-by \$key] [yield {a: \$key, sq: [\$sum \$group/qty], n: \$count}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fcp_eval(prog, true)
		if !name.starts_with('miss') {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_calc_par
			fused := fcp_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'par' && workers == 4 {
				assert g_fl_calc_par > before, '${name} on ${workers}: the computed columns were read on the caller\'s thread'
			}
			if workers == 1 {
				assert g_fl_calc_par == before, '${name} on ${workers}: one worker read the columns on workers'
			}
		}
		// the switch: chunk after chunk on the caller's thread, the same bytes
		g_fl_calc_par_off = true
		g_fused_workers = 4
		before := g_fl_calc_par
		fused := fcp_eval(prog, false)
		g_fl_calc_par_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_calc_par == before, '${name} off: the columns were read on the workers'
	}
}
