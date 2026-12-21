module code

import os

// fused_rec_field_test.v — cx-core-code#163 (TPC-H q16, cx interpreted): a map of records the fused
// map pass builds ([?for-map [in $p $part] … [yield-map $p.p_partkey $p]]) is read by a later
// kernel's field lookups ([$map:get $parts K].p_brand, .p_type, .p_size) through tables made from
// the list's columns over the pass's kept rows, the key slots placed ONCE for the map and shared by
// every field's table (fm_rec_table) — not one table per field read back from the map's entries,
// each entry's record field and text hashed (fl_lookup_table: 14 % of a q16 sample). Each answer as
// the walker's.
//
// The cases: q16's shape (two text fields, one of them a dictionary, and an int field as a tuple
// group key, a [where] on the map pass), a float field summed, and a field the records do not hold
// (the walker's to answer: no table).

fn frc_parts(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,b,t,s,x'
	mut x := u64(163016)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i * 3 + 1},Brand#${r % 5 + 1}${r % 3 + 1},${['SMALL', 'MEDIUM', 'LARGE', 'PROMO'][int(r % 4)]} ${['PLATED', 'BRUSHED', 'POLISHED'][int((r >> 4) % 3)]} T${(r >> 8) % 7},${(r >> 12) % 50 + 1},${r % 1000}.5'
	}
	return sb.join('\n') + '\n'
}

fn frc_lines(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,q'
	mut x := u64(163017)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 36000 + 1},${r % 97}'
	}
	return sb.join('\n') + '\n'
}

struct FrcCase {
	q    string
	tabs int
	keys int
}

fn frc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_record_maps_field_lookups_read_tables_made_from_its_columns_with_one_key_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rec-field-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	pp := os.join_path(dir, 'p.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(pp, frc_parts(12000)) or { panic(err) }
	os.write_file(pl, frc_lines(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$p0 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n      [= \$ps [?for [in \$r \$p0] [yield {k: [cast \$r.k :int], b: \$r.b, t: \$r.t, s: [cast \$r.s :int], x: [cast \$r.x :float]}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$li [?for [in \$r \$l0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :int]}]]]\n"
	// name: (program, field tables made, key tables made)
	cases := {
		// q16: three fields of one record map as the group's key, distinct suppliers counted
		'q16':     FrcCase{q: '[= \$m [?for-map [in \$p \$ps] [where [not [= \$p.b "Brand#12"]]] [where [not [\$str:starts-with \$p.t "MEDIUM POLISHED"]]] [yield-map \$p.k \$p]]]
			[?to-array [?for [in \$x \$li] [where [\$present [\$map:get \$m \$x.ok]]] [= \$p [\$map:get \$m \$x.ok]] [= \$s \$x.q]
				[group-by (\$p.b, \$p.t, \$p.s)] [= \$n [\$count [\$distinct \$group/s]]]
				[order-by \$n desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]]
				[yield {b: [\$nth \$key 1], t: [\$nth \$key 2], s: [\$nth \$key 3], n: \$n}]]]', tabs: 3, keys: 1}
		// a text and an int field as the group's key: two tables, one key table
		'pair':    FrcCase{q: '[= \$m [?for-map [in \$p \$ps] [where [< \$p.s 30]] [yield-map \$p.k \$p]]]
			[?to-array [?for [in \$x \$li] [where [\$present [\$map:get \$m \$x.ok]]] [= \$p [\$map:get \$m \$x.ok]]
				[group-by (\$p.b, \$p.s)] [order-by [\$nth \$key 1] [\$nth \$key 2]] [yield {b: [\$nth \$key 1], s: [\$nth \$key 2], n: [\$count \$group]}]]]', tabs: 2, keys: 1}
		// a float field summed by a text field (another grouped pass's reads: the answer only)
		'float':   FrcCase{q: '[= \$m [?for-map [in \$p \$ps] [where [< \$p.s 30]] [yield-map \$p.k \$p]]]
			[?to-array [?for [in \$x \$li] [where [\$present [\$map:get \$m \$x.ok]]] [= \$p [\$map:get \$m \$x.ok]] [= \$v \$p.x]
				[group-by \$p.b] [order-by \$key] [yield {b: \$key, v: [\$sum \$group/v]}]]]', tabs: -1, keys: -1}
		// a field no record holds: the walker's refusal, no table
		'missing': FrcCase{q: '[= \$m [?for-map [in \$p \$ps] [yield-map \$p.k \$p]]]
			[?to-array [?for [in \$x \$li] [where [\$present [\$map:get \$m \$x.ok]]] [= \$p [\$map:get \$m \$x.ok]]
				[group-by \$p.zz] [order-by \$key] [yield {z: \$key, n: [\$count \$group]}]]]', tabs: 0, keys: 0}
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, c in cases {
			q, want_tabs, want_keys := c.q, c.tabs, c.keys
			prog := head + '  ' + q + ']'
			walk := frc_eval(prog, true)
			t0 := g_fm_rec_tables
			k0 := g_fm_rec_keys
			fused := frc_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if name != 'missing' {
				assert !walk.starts_with('ERR '), '${name}: ${walk}'
			}
			if want_tabs < 0 {
				continue
			}
			assert g_fm_rec_tables - t0 == u64(want_tabs), '${name} on ${workers}: ${g_fm_rec_tables - t0} field tables made from the columns, want ${want_tabs}'
			assert g_fm_rec_keys - k0 == u64(want_keys), '${name} on ${workers}: ${g_fm_rec_keys - k0} key tables placed, want ${want_keys}'
		}
	}
}
