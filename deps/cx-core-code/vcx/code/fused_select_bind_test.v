module code

import os

// fused_select_bind_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a selection whose
// bindings are lookups of records (and a lookup by a bound record's field), ordered by their fields
// and cut by a [limit],
//
//   [?to-array [?for [in $x $offers]
//     [where [$present [$map:get $brass $x.ps_partkey]]] [where [= $x.ps_supplycost [$map:get $least $x.ps_partkey]]]
//     [= $s [$map:get $sup $x.ps_suppkey]] [= $p [$map:get $brass $x.ps_partkey]] [= $nn [$map:get $nat $s.s_nationkey]]
//     [order-by $s.s_acctbal desc $nn $s.s_name $p.p_partkey] [limit 100]
//     [yield {s_acctbal: $s.s_acctbal, s_name: $s.s_name, n_name: $nn, p_partkey: $p.p_partkey, …}]]]
//
// (TPC-H q02 as the colbars kit writes it) runs on the columns — each binding read where it is
// named, the order-by keys and the yield's values lookups of the records' fields — and answers the
// walker's bytes on 0 and 4 workers. A [where] after a binding that steps a lookup stays the
// walker's. Before the fix q02 refused at 47:26 under CX_STRICT_FALLBACK=1 ('[?for generator
// filter filter binding binding binding order_by limit]').

fn fsb_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_selection_ordered_by_bound_record_lookups_runs_on_the_columns() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-select-bind-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	nations := ['FRANCE', 'GERMANY', 'ROMANIA', 'RUSSIA', 'UNITED KINGDOM']
	mut x := u64(272002)
	mut sb := []string{cap: 401}
	sb << 'sk,name,nk,bal,phone'
	for sk in 1 .. 401 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${sk},Supplier#${sk:09},${r % 7},${f64(r % 1000000) / 100.0 - 999.0:.2f},${r % 90 + 10}-555'
	}
	mut pb := []string{cap: 1001}
	pb << 'pk,mfgr'
	for pk in 1 .. 1001 {
		pb << '${pk},Manufacturer#${pk % 5 + 1}'
	}
	mut ob := []string{cap: 8001}
	ob << 'pk,sk,cost'
	for _ in 0 .. 8000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ob << '${r % 1000 + 1},${(r >> 10) % 400 + 1},${(r >> 20) % 20}.5'
	}
	spth := os.join_path(dir, 'sup.csv')
	ppth := os.join_path(dir, 'part.csv')
	opth := os.join_path(dir, 'off.csv')
	os.write_file(spth, sb.join('\n') + '\n') or { panic(err) }
	os.write_file(ppth, pb.join('\n') + '\n') or { panic(err) }
	os.write_file(opth, ob.join('\n') + '\n') or { panic(err) }
	mut nat := []string{}
	for i, n in nations {
		nat << '${i}: "${n}"'
	}
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${spth}' \"r\"]]]\n      [= \$supplier [?for [in \$r \$r0] [yield {s_suppkey: [cast \$r.sk :int], s_name: \$r.name, s_nationkey: [cast \$r.nk :int], s_acctbal: [cast \$r.bal :float], s_phone: \$r.phone}]]]\n      [= \$r1 [\$csv:rows [\$io:open '${ppth}' \"r\"]]]\n      [= \$part [?for [in \$r \$r1] [yield {p_partkey: [cast \$r.pk :int], p_mfgr: \$r.mfgr}]]]\n      [= \$r2 [\$csv:rows [\$io:open '${opth}' \"r\"]]]\n      [= \$offers [?for [in \$r \$r2] [yield {ps_partkey: [cast \$r.pk :int], ps_suppkey: [cast \$r.sk :int], ps_supplycost: [cast \$r.cost :float]}]]]\n      [= \$nat {${nat.join(', ')}}]\n      [= \$sup [?for-map [in \$s \$supplier] [where [< \$s.s_nationkey 5]] [yield-map \$s.s_suppkey \$s]]]\n      [= \$brass [?for-map [in \$p \$part] [where [< \$p.p_partkey 700]] [yield-map \$p.p_partkey \$p]]]\n      [= \$least [?to-map [?for [in \$o \$offers] [= \$c \$o.ps_supplycost] [group-by \$o.ps_partkey] [yield (\$key, [\$min \$group/c])]]]]\n"
	qs := {
		'q02':  '[?to-array [?for [in \$x \$offers] [where [\$present [\$map:get \$brass \$x.ps_partkey]]] [where [\$present [\$map:get \$sup \$x.ps_suppkey]]] [where [= \$x.ps_supplycost [\$map:get \$least \$x.ps_partkey]]] [= \$s [\$map:get \$sup \$x.ps_suppkey]] [= \$p [\$map:get \$brass \$x.ps_partkey]] [= \$nn [\$map:get \$nat \$s.s_nationkey]] [order-by \$s.s_acctbal desc \$nn \$s.s_name \$p.p_partkey] [limit 100] [yield {s_acctbal: \$s.s_acctbal, s_name: \$s.s_name, n_name: \$nn, p_partkey: \$p.p_partkey, p_mfgr: \$p.p_mfgr, s_phone: \$s.s_phone}]]]'
		'field': '[?to-array [?for [in \$x \$offers] [where [\$present [\$map:get \$sup \$x.ps_suppkey]]] [= \$c \$x.ps_supplycost] [= \$s [\$map:get \$sup \$x.ps_suppkey]] [order-by \$c desc \$s.s_name \$x.ps_partkey] [limit 20] [yield {c: \$c, n: \$s.s_name}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in qs {
			prog := head + '  [\$string ' + q + ']]'
			walk := fsb_eval(prog, true)
			before := g_fused_select_runs
			kept := g_fs_ord_kept
			fused := fsb_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			// cx-core-code#163 (q02): a few kept rows of many — the lookup keys are read over those rows only
			if name == 'q02' {
				assert g_fs_ord_kept > kept, 'q02 on ${workers}: the [order-by]\'s lookup keys were not read over the kept rows only'
			}
			assert g_fused_select_runs > before, '${name} on ${workers}: the selection did not run (the bindings walked)'
		}
		// a [where] after a binding that steps a lookup: the walker's answer either way
		wp := head + '  [\$string [?to-array [?for [in \$x \$offers] [= \$s [\$map:get \$sup \$x.ps_suppkey]] [= \$k \$s.s_nationkey] [where [< \$x.ps_partkey 50]] [order-by \$k] [yield {k: \$k}]]]]]'
		assert fsb_eval(wp, true) == fsb_eval(wp, false), 'a where after a stepping binding on ${workers}: the answers differ'
	}
}
