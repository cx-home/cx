module code

import os

// fused_ord_packed_test.v — cx-core-code#163 (cx pivots TPC-H q16, cx interpreted): an aggregate
// answer's [order-by] whose keys are ints, or text keys read as their strings' ranks, is sorted by
// one packed u64 per group (each key's offset from its least value, a descending key's from its
// greatest, the group's position last) in an LSD radix sort: no comparison per pair. The order is
// the walker's (a stable sort: the position breaks every tie).
//
// TPC-H q16 at SF1 on box-p (a sample of a loop of its passes, kit core bc985a09): the merge sort of
// its 18k groups by [order-by $n desc [$nth $key 1] [$nth $key 2] [$nth $key 3]] (two text keys)
// was 14 % of the loop, fa_ord_lt comparing strings per pair.

fn fop_csv(rows int, with_null bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,b,t,s,v'
	mut x := u64(272160)
	brands := ['Brand#11', 'Brand#12', 'Brand#23', 'Brand#45', 'Brand#5', 'brand#9', 'Brand#10']
	types := ['ECONOMY POLISHED COPPER', 'LARGE PLATED STEEL', 'PROMO POLISHED STEEL',
		'SMALL BRUSHED NICKEL', 'STANDARD ANODIZED BRASS', 'MEDIUM ANODIZED STEEL', '12', '9',
		'10:30:00', 'Ünïcode', '']
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		b := if with_null && r % 97 == 0 { '' } else { brands[int(r % u64(brands.len))] }
		sb << '${i},${b},${types[int((r >> 7) % u64(types.len))]},${(r >> 13) % 9},${(r >> 17) % 40}'
	}
	return sb.join('\n') + '\n'
}

fn fop_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fop_head(path string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], b: [?if [= \$r.b \"\"] [then null] [else \$r.b]], t: \$r.t, s: [cast \$r.s :int], v: [cast \$r.v :int]}]]]\n"
}

fn test_an_aggregate_answer_of_int_and_text_order_keys_is_sorted_packed() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ord-packed-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fop_csv(30000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	cases := {
		'q16':      '[?to-array [?for [in \$x \$rs] [where [> \$x.v 3]] [= \$w \$x.v] [group-by (\$x.b, \$x.t, \$x.s)] [= \$n [\$count [\$distinct \$group/w]]] [order-by \$n desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]] [yield {b: [\$nth \$key 1], t: [\$nth \$key 2], s: [\$nth \$key 3], n: \$n}]]]'
		'desc':     '[?to-array [?for [in \$x \$rs] [= \$w \$x.v] [group-by \$x.t] [order-by \$key desc] [yield {t: \$key, v: [\$sum \$group/w]}]]]'
		'int-text': '[?to-array [?for [in \$x \$rs] [= \$w \$x.v] [group-by (\$x.s, \$x.t)] [order-by [\$nth \$key 1] [\$nth \$key 2] desc] [yield {s: [\$nth \$key 1], t: [\$nth \$key 2], v: [\$sum \$group/w]}]]]'
		'sum-desc': '[?to-array [?for [in \$x \$rs] [= \$w \$x.v] [group-by (\$x.b, \$x.s)] [order-by [\$sum \$group/w] desc] [yield {b: [\$nth \$key 1], s: [\$nth \$key 2], v: [\$sum \$group/w]}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := fop_head(p) + '  ' + q + ']'
			walk := fop_eval(prog, true)
			runs := g_fused_agg_runs
			before := g_fa_ord_packed
			fused := fop_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_agg_runs > runs, '${name} on ${workers}: the aggregate kernels did not answer it'
			assert g_fa_ord_packed > before, '${name} on ${workers}: the groups were not sorted packed'
		}
	}
}
