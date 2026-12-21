module code

import os

// fused_agg_limit_test.v — cx-core-code#163 (cx pivots TPC-H, cx interpreted): a [limit N] or
// [take N] of a literal count after a grouping's [order-by] (or after the group-by alone) is
// answered by the aggregate kernels (fused_agg.v): the groups in the answer's order, cut to the
// first N, each as the walker answers it.
//
// TPC-H q10 at SF1 on box-p (box-p-B163t3, head 00559bb7f): 276.4 ms against pandas' 190.9 (1.45x).
// Its $ans —
//
//   [?for [in $l $li] [where …] [where [$present [$map:get $q4 $l.l_orderkey]]]
//     [= $rev [* $l.l_extendedprice [- 1 $l.l_discount]]] [group-by [$map:get $q4 $l.l_orderkey]]
//     [= $c [$map:get $cust $key]] [= $revenue [$sum $group/rev]] [order-by $revenue desc] [limit 20]
//     [yield {…}]]
//
// — took the aggregate kernels' plan only up to the [order-by] (fa_plan took a yield and one
// [order-by] as the last clause), so the [limit] sent every group through the grouped pass's row
// kernels: 190-210 ms of the query, where the same grouping without the [limit] took 11 ms.

fn falim_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,p,d,f'
	mut x := u64(163010)
	for _ in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 5000 + 1},${r[1] % 1500 + 1},${r[2] % 90000 + 100}.${r[2] % 97 + 2},0.0${r[3] % 10},${['R', 'N', 'N'][r[4] % 3]}'
	}
	return sb.join('\n') + '\n'
}

fn falim_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_limit_after_the_groups_order_runs_in_the_aggregate_kernels() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-limit-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, falim_csv(40000)) or { panic(err) }
	// the orders: each order key once (q10's $q4 is a map of them, built by the fused map pass, not by
	// a grouping, so the aggregate kernels' count is the query's own)
	po := os.join_path(dir, 'o.csv')
	mut ob := ['ok,ck']
	for k in 1 .. 2500 {
		ob << '${k},${(k * 7919) % 1300 + 1}'
	}
	os.write_file(po, ob.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], p: [cast \$r.p :float], d: [cast \$r.d :float], f: \$r.f}]]]\n      [= \$o0 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n      [= \$os [?for [in \$r \$o0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int]}]]]\n      [= \$q4 [?for-map [in \$r \$os] [yield-map \$r.ok \$r.ck]]]\n"
	cases := {
		// q10's shape: a lookup [where], a computed binding, a grouping by a lookup, the sum bound
		// after the barrier, ordered descending, the first 20
		'q10':        '[?to-array [?for [in \$l \$li] [where [= \$l.f "R"]] [where [\$present [\$map:get \$q4 \$l.ok]]]
				[= \$rev [* \$l.p [- 1 \$l.d]]] [group-by [\$map:get \$q4 \$l.ok]] [= \$revenue [\$sum \$group/rev]]
				[order-by \$revenue desc] [limit 20] [yield {k: \$key, r: \$revenue}]]]'
		// a [take] of an ordered grouping by a field, two order keys
		'take':       '[?to-array [?for [in \$l \$li] [= \$q \$l.p] [group-by \$l.ck] [order-by \$count desc \$key] [take 7] [yield (\$key, \$count, [\$max \$group/q])]]]'
		// a [limit] with no [order-by]: the first groups in first-appearance order
		'unordered':  '[?to-array [?for [in \$l \$li] [= \$q \$l.p] [group-by \$l.ok] [limit 5] [yield {k: \$key, s: [\$sum \$group/q]}]]]'
		// a count above the groups' number, and a [limit 0]
		'over':       '[?to-array [?for [in \$l \$li] [group-by \$l.f] [order-by \$key] [limit 100] [yield (\$key, \$count)]]]'
		'zero':       '[?to-array [?for [in \$l \$li] [group-by \$l.ck] [order-by \$key] [limit 0] [yield (\$key, \$count)]]]'
		// a [where] on the groups, then the order and two counts (the smaller cuts)
		'having-two': '[?to-array [?for [in \$l \$li] [= \$q \$l.p] [group-by \$l.ck] [where [> \$count 20]] [order-by [\$sum \$group/q] desc] [limit 9] [take 4] [yield {k: \$key, n: \$count}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := falim_eval(prog, true)
			before := g_fused_agg_runs
			fused := falim_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_agg_runs > before, '${name} on ${workers}: the aggregate kernels did not answer the grouping'
		}
	}
}
