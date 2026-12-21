module code

import os

// fused_agg_pres_test.v — cx-core-code#163 (cx pivots TPC-H q22, cx interpreted): a [?to-map] of a
// grouping by one narrow int key whose value is a literal ([yield ($key, true)]) is a LAZY map with a
// presence table beside it (fa_pres_to_map, fl_pre_put): a later kernel's [$present [$map:get M K]]
// reads the table, and no entry, node or index is made until a read needs one. Any other read of
// the map (its value through [$map:get], the map itself) answers what the eager map answers.
//
// TPC-H q22 at SF1 on box-p (box-p-B4q22dense2, core a4932356): 15.0 ms against pandas' 12.9. Its
//
//   [= $buyers [?to-map [?for [in $o $orders] [group-by $o.o_custkey] [yield ($key, true)]]]]
//
// built 100k entries and their index (cx__mk_map_node, a third of $buyers in a sample), and
// $ans's [where [not [$present [$map:get $buyers $c.c_custkey]]]] read that index: the lookup
// table refuses a bool value.

fn fapres_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,p,t'
	mut x := u64(163222)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// ck: 1..15000, two of three keys used (q22's o_custkey)
		ck := (r[0] % 10000) / 2 * 3 + 1 + r[0] % 2
		sb << '${i + 1},${ck},${r[1] % 9000 + 100},${r[2] % 7 + 10}'
	}
	return sb.join('\n') + '\n'
}

fn fapres_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_to_map_of_a_dense_grouping_with_a_literal_value_is_a_presence_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-pres-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fapres_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], p: [cast \$r.p :int], t: [cast \$r.t :int]}]]]\n      [= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]]\n"
	// the probes a kernel answers from the presence table (g_fl_pre_hits)
	probe := {
		// q22's $ans: customers (here: orders by ok) with no order, grouped
		'q22-ans': '[?to-array [?for [in \$c \$o] [where [> \$c.p 4000]] [where [not [\$present [\$map:get \$b \$c.ok]]]] [= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
		'present': '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$b \$c.ok]]] [= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
	}
	// other reads of the map: the eager map's answers
	other := {
		'whole': '\$b'
		'get':   '[?to-array [?for [in \$k [1, 2, 3, 4, 5, 9000, 14999, 15000, 15001]] [yield [\$map:get \$b \$k]]]]'
		'value': '[?to-array [?for [in \$c \$o] [where [= [\$map:get \$b \$c.ok] true]] [= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
	}
	for workers in [0, 1, 4] {
		g_fused_workers = workers
		for name, q in probe {
			prog := head + '  ' + q + ']'
			walk := fapres_eval(prog, true)
			before := g_fa_pres_maps
			hits := g_fl_pre_hits
			fused := fapres_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fa_pres_maps > before, '${name} on ${workers}: the [?to-map] was not a presence table'
			assert g_fl_pre_hits > hits, '${name} on ${workers}: the [\$present] probe did not read the presence table'
		}
		for name, q in other {
			prog := head + '  ' + q + ']'
			walk := fapres_eval(prog, true)
			fused := fapres_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		}
	}
}
