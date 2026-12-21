module code

import os

// fused_key_dict_test.v — cx-core-code#309 (cx pivots TPC-H q09, cx build --native): a grouping
// whose [where]s keep at most half the list gathers the kept rows and reads its key parts over
// them (fl_agg_filtered); a key part that is a text lookup ([$map:get $nm $l.fk], q09's nation
// name by supplier) becomes a dictionary column for the grouped pass. It was made by pushing
// every kept row's text into a column builder on the caller's thread — the text hashed and
// compared a row: q09 at SF1 on box-p (cell box-p-cea22, core f4ba9937, 1 ms samples) spent 9 of the
// caller's 36 query ms under cx.Column_dict_push for 320,000 kept lines of 25 names. The lookup
// already answers each row's index among its texts: the column is those indices over one
// dictionary of the lookup's distinct texts, made once. The answers stay the walker's bytes on 1
// and 4 workers: three names for 300,000 keys, 2,352 dates, groups in the order of their first
// rows (no [order-by]: the order the old column's first-seen codes gave), the name beside a slice
// and beside a field, a kept row whose key misses, and the switch.

fn fkd_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,fk,mk,rf,d,q,p,disc'
	mut x := u64(309039)
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// fk: a key every row's id answers; mk: one in eleven past the last id
		sb << '${i + 1},${r[0] % u64(rows) + 1},${r[1] % u64(rows + rows / 10) + 1},${['R', 'A', 'N'][r[2] % 3]},199${r[2] % 7 + 2}-${r[3] % 12 + 1:02}-${r[4] % 28 + 1:02},${r[1] % 50 + 1},${f64(r[4] % 1000000) / 100.0:.2f},0.0${r[0] % 10}'
	}
	return sb.join('\n') + '\n'
}

fn fkd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fkd_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], fk: [cast \$r.fk :int], mk: [cast \$r.mk :int], rf: \$r.rf, d: \$r.d, q: [cast \$r.q :float], p: [cast \$r.p :float], disc: [cast \$r.disc :float]}]]]\n" +
		'      [= \$nm [?for-map [in \$x \$li] [yield-map \$x.id \$x.rf]]]\n' +
		'      [= \$dm [?for-map [in \$x \$li] [yield-map \$x.id \$x.d]]]\n'
}

fn test_a_filtered_groupings_text_lookup_key_is_the_lookups_indices_over_one_dictionary() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-key-dict-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_kdict_off = false
	}
	p := os.join_path(dir, 'li.csv')
	// 300,000 rows; the [where] keeps the last three years of seven: two gathered chunks
	os.write_file(p, fkd_csv(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fkd_head(p)
	w := '[where [>= \$l.d "1996-01-01"]]'
	// [0] the program, [1] 'dict': the key part's column is made from the lookup's indices
	progs := {
		// three names for 300,000 keys, the groups in the order of their first rows
		'first': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$nm \$l.fk]] [yield {a: \$key, sq: [\$sum \$group/qty], n: \$count}]]]', 'dict']
		'key':   ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$nm \$l.fk]] [order-by \$key] [yield {a: \$key, sq: [\$sum \$group/qty], n: \$count}]]]', 'dict']
		// 2,352 dates, in the order of their first rows and by key
		'dates': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$dm \$l.fk]] [yield {a: \$key, sq: [\$sum \$group/qty], n: \$count}]]]', 'dict']
		'dateo': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$dm \$l.fk]] [order-by \$key desc] [yield {a: \$key, n: \$count}]]]', 'dict']
		// q09: the name beside a slice, a lookup in the float fold
		'q09':   ['[?to-array [?for [in \$l \$li] ${w} [= \$amt [* \$l.p [- 1 \$l.disc]]] [group-by ([\$map:get \$nm \$l.fk], [\$str:slice \$l.d 1 4])] [order-by \$key] [yield {a: [\$nth \$key 1], y: [cast [\$nth \$key 2] :int], s: [\$sum \$group/amt], n: \$count}]]]', 'dict']
		// two lookups the key, and a lookup beside a field
		'two':   ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by ([\$map:get \$nm \$l.fk], [\$map:get \$nm \$l.id])] [yield {a: [\$nth \$key 1], b: [\$nth \$key 2], sq: [\$sum \$group/qty], n: \$count}]]]', 'dict']
		'field': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by ([\$map:get \$nm \$l.fk], \$l.rf)] [yield {a: [\$nth \$key 1], b: [\$nth \$key 2], sq: [\$sum \$group/qty], n: \$count}]]]', 'dict']
		// a kept row whose key misses: the grouped pass's, then the walker's absent
		'missk': ['[?to-array [?for [in \$l \$li] ${w} [= \$qty \$l.q] [group-by [\$map:get \$nm \$l.mk]] [order-by \$key] [yield {a: \$key, sq: [\$sum \$group/qty], n: \$count}]]]', '']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fkd_eval(prog, true)
		if !name.starts_with('miss') {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_kdict_cols
			fused := fkd_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'dict' {
				assert g_fl_kdict_cols > before, '${name} on ${workers}: the key part\'s texts were pushed a row at a time'
			}
		}
		// the switch: every kept row's text pushed, the same bytes
		g_fl_kdict_off = true
		g_fused_workers = 4
		before := g_fl_kdict_cols
		fused := fkd_eval(prog, false)
		g_fl_kdict_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_kdict_cols == before, '${name} off: the key part\'s column was made from the indices'
	}
}
