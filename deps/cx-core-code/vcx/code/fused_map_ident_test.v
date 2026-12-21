module code

import os

// fused_map_ident_test.v — cx-core-code#309 (cx pivots TPC-H q04 / q21, cx build --native): the
// lazy map a [?to-map] of a dense grouping with a literal value answers (fa_pres_to_map) takes the
// groups' keys as they are when the answer is in the groups' own order — no [order-by], [limit] or
// [where] after the grouping reordered or dropped one — as fa_int_to_map does, and both builders
// write their tables with no bounds check a cell. fa_pres_to_map copied every key into a new array
// a cell at a time before it marked the table (5 of the caller's 11 serial ms in q04 at SF1 on
// box-p, cell box-p-cea23, 1 ms samples: 1.4 million order keys; fa_int_to_map 9 of q21's 26). The
// answers stay the walker's bytes on 1 and 4 workers: the whole map, a probe, the count; an
// ordered grouping (not the groups' order) and the switch off copy the keys as before.

fn fmi_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,p,t'
	mut x := u64(309043)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		ck := (r[0] % 10000) / 2 * 3 + 1 + r[0] % 2
		sb << '${i + 1},${ck},${r[1] % 9000 + 100},${r[2] % 7 + 10}'
	}
	return sb.join('\n') + '\n'
}

fn fmi_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_presence_map_in_the_groups_order_takes_their_keys_as_they_are() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-ident-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 153 (pres_bits, cx-core-code#273) answers a presence map before the dense grouping: off
	// here, so these cases read the dense grouping's own pass (fused_pres_bits_test.v reads 153)
	g_fa_pres_bits_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmi_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], p: [cast \$r.p :int], t: [cast \$r.t :int]}]]]\n"
	// [0] the map, [1] 'own': the answer is in the groups' own order
	maps := {
		// q22's $buyers / q04's late orders: the key and a literal
		'pres':    ['[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]]', 'own']
		// a count beside it: fa_int_to_map's map, the same reads
		'count':   ['[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]]', '']
		// the groups reordered: the keys in the answer's order
		'ordered': ['[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [order-by \$key desc] [yield (\$key, true)]]]]', '']
	}
	reads := {
		'whole': '\$b'
		'probe': '[?to-array [?for [in \$c \$o] [where [> \$c.p 4000]] [where [not [\$present [\$map:get \$b \$c.ok]]]] [= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
		'n':     '[\$count \$b]'
	}
	for name, mp in maps {
		for rname, rd in reads {
			prog := head + '      ' + mp[0] + '\n  ' + rd + ']'
			walk := fmi_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name} ${rname}: ${walk.limit(200)}'
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fa_pres_idents
				fused := fmi_eval(prog, false)
				assert walk == fused, '${name} ${rname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if mp[1] == 'own' {
					assert g_fa_pres_idents > before, '${name} ${rname} on ${workers}: the keys were copied'
				} else {
					assert g_fa_pres_idents == before, '${name} ${rname} on ${workers}: keys out of the groups\' order were taken as they are'
				}
			}
			// the switch: the keys copied, the same bytes
			g_fa_pres_ident_off = true
			g_fused_workers = 4
			before := g_fa_pres_idents
			off := fmi_eval(prog, false)
			g_fa_pres_ident_off = false
			assert walk == off, '${name} ${rname} off: the answer ${off.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fa_pres_idents == before, '${name} ${rname} off: the keys were taken as they are'
		}
	}
}
