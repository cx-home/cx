module code

import os

// fused_map_dir_bits_test.v — cx-core-code#309 piece 130 (map_dir_bits): a text value map by key
// whose keys ascend in row order is held as a bit a key value and a rank a word.
//
// fm_lookup_par (fused_map_par.v) makes a [?for-map] of an int key whose keys span at most
// fm_dir_span cells a key a table by key value (`dir`): one 8-byte cell a key value. TPC-H q12's
// $prio and q09's $oyear key 1.5 M orders by o_orderkey (1 .. 6,000,000): a 48 MB table zero-filled
// and written for 1.5 M texts of five (q12) or seven (q09) values — on box-p, q12's samples are 18 %
// bzero and q12 is 1.6x its bar (STREAMS-box-p/state/measure/cea46, #273's profile table).
//
// Now, when every range's keys ascend and the ranges follow one another, the table is piece 97's
// form (fa_dir_bits_of): a bit a key value, the rank of each word's first key — a key's rank is its
// place among the kept rows, so its value index is drix[rank] (each kept row's merged text index).
// 6 M bits and a u32 a key: about 7 MB in place of 48. Every reader (fl_lookup_find, fl_lookup_lane,
// the probe, the comparison) answers the same value index for each key, so the answers are the
// walker's; keys out of order keep the cell a key value.

fn fdb_csv(dir string) (string, string) {
	prios := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	mut ob := []string{cap: 300001}
	ob << 'ok,pr,d,t'
	mut x := u64(309130)
	for i in 0 .. 300000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ob << '${i * 4 + 1},${prios[r % 5]},199${(r >> 4) % 7 + 2}-0${(r >> 8) % 9 + 1}-1${(r >> 12) % 9},${(r >> 16) % 7 + 10}'
	}
	mut lb := []string{cap: 600001}
	lb << 'lok,t'
	for _ in 0 .. 600000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// a key the orders hold three times in four (k * 4 + 1), else one they do not
		k := r % 300000
		lok := if (r >> 20) % 4 == 0 { k * 4 + 2 } else { k * 4 + 1 }
		lb << '${lok},${(r >> 24) % 7 + 10}'
	}
	po := os.join_path(dir, 'o.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(po, ob.join('\n') + '\n') or { panic(err) }
	os.write_file(pl, lb.join('\n') + '\n') or { panic(err) }
	return po, pl
}

fn fdb_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fdb_head(po string, pl string, mapx string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n" +
		"[?let [= \$o0 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n" +
		'      [= \$o [?for [in \$r \$o0] [yield {ok: [cast \$r.ok :int], rk: [- 2000000 [cast \$r.ok :int]], pr: \$r.pr, d: \$r.d, t: [cast \$r.t :int]}]]]\n' +
		"      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$l0] [yield {lok: [cast \$r.lok :int], lrk: [- 2000000 [cast \$r.lok :int]], t: [cast \$r.t :int]}]]]\n' +
		'      [= \$m ' + mapx + ']\n'
}

fn test_a_text_map_by_ascending_keys_is_a_bit_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-dir-bits-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_dir_bits_off = false
	}
	po, pl := fdb_csv(dir)
	caps_set_all()
	effects_trace_disable()
	// [1] 'bits': the table takes the bit form; '': keys out of order or int values keep the cells
	maps := {
		'prio':  ['[?for-map [in \$x \$o] [yield-map \$x.ok \$x.pr]]', 'ok', 'bits']
		'slice': ['[?for-map [in \$x \$o] [yield-map \$x.ok [\$str:slice \$x.d 1 4]]]', 'ok', 'bits']
		'kept':  ['[?for-map [in \$x \$o] [where [< \$x.t 15]] [yield-map \$x.ok \$x.pr]]', 'ok', 'bits']
		'desc':  ['[?for-map [in \$x \$o] [yield-map \$x.rk \$x.pr]]', 'rk', '']
	}
	mut bits := u64(0)
	for mname, mx in maps {
		lk := if mx[1] == 'rk' { 'lrk' } else { 'lok' }
		reads := {
			'group': '[?to-array [?for [in \$y \$li] [where [\$present [\$map:get \$m \$y.${lk}]]] [= \$p [\$map:get \$m \$y.${lk}]] [= \$hi [?if [or [= \$p "1-URGENT"] [= \$p "1993"]] [then 1] [else 0]]] [group-by \$y.t] [order-by \$key] [yield {t: \$key, hi: [\$sum \$group/hi], n: \$count}]]]'
			'cmp':   '[?to-array [?for [in \$y \$li] [where [= [\$map:get \$m \$y.${lk}] "3-MEDIUM"]] [group-by \$y.t] [order-by \$key] [yield {t: \$key, n: \$count}]]]'
			'key':   '[?to-array [?for [in \$y \$li] [where [\$present [\$map:get \$m \$y.${lk}]]] [group-by [\$map:get \$m \$y.${lk}]] [order-by \$key] [yield {p: \$key, n: \$count}]]]'
			'get':   '[?to-array [?for [in \$k [-3, 0, 1, 2, 5, 13, 1199997, 1199999, 1200001, 1999999, 1999995, 9999999]] [yield [\$map:get \$m \$k]]]]'
		}
		for rname, rd in reads {
			prog := fdb_head(po, pl, mx[0]) + '  ' + rd + ']'
			walk := fdb_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${mname} ${rname}: ${walk.limit(200)}'
			for workers in [2, 4, 7] {
				g_fused_workers = workers
				before := g_fm_dir_bits
				fused := fdb_eval(prog, false)
				assert walk == fused, '${mname} ${rname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				got := g_fm_dir_bits - before
				if mx[2] == 'bits' && rname != 'get' {
					assert got > 0, '${mname} ${rname} on ${workers}: the table by ascending keys was not made as bits'
				}
				if mx[2] == '' {
					assert got == 0, '${mname} ${rname} on ${workers}: a table by keys out of order was made as bits'
				}
				bits += got
				// the switch: a cell a key value, as before — the same answer
				g_fm_dir_bits_off = true
				b2 := g_fm_dir_bits
				off := fdb_eval(prog, false)
				g_fm_dir_bits_off = false
				assert off == fused, '${mname} ${rname} on ${workers}: the answers differ with the switch'
				assert g_fm_dir_bits == b2, '${mname} ${rname} on ${workers}: the switch did not hold'
			}
		}
	}
	assert bits > 0
}

fn test_an_int_value_map_keeps_its_cells() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-dir-bits-int-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	po, pl := fdb_csv(dir)
	caps_set_all()
	effects_trace_disable()
	prog := fdb_head(po, pl, '[?for-map [in \$x \$o] [yield-map \$x.ok \$x.t]]') +
		'  [?to-array [?for [in \$y \$li] [where [\$present [\$map:get \$m \$y.lok]]] [= \$v [\$map:get \$m \$y.lok]] [group-by \$y.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]]'
	walk := fdb_eval(prog, true)
	for workers in [2, 4] {
		g_fused_workers = workers
		before := g_fm_dir_bits
		fused := fdb_eval(prog, false)
		assert walk == fused, 'on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fm_dir_bits == before, 'on ${workers}: an int value map was made as bits'
	}
}
