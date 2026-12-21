module code

import os

// fused_ord_text_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): an aggregate answer
// ordered by a text key part ([order-by … [$nth $key 1]], TPC-H q16's brand and type) reads that
// key's strings from the key column once and compares them as strings (fa_ord_key's text arm), not
// one node per group through node_compare's number / duration / time-of-day probes — each answer as
// the walker's, ties and directions included.
//
// TPC-H q16 sorts its 1 421 groups (SF0.1) by the distinct-supplier count, then brand, type and
// size: the sort was 27 % of the grouping's samples (fa_ord_lt -> node_compare), q16 1.13x pandas at
// SF1 on box-1. A text key with a null keeps node_compare's order (the node arm).

fn fot_csv(rows int, with_null bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,b,t,s,v'
	mut x := u64(272160)
	brands := ['Brand#11', 'Brand#12', 'Brand#23', 'Brand#45', 'Brand#5', 'brand#9', 'Brand#10']
	types := ['ECONOMY POLISHED COPPER', 'LARGE PLATED STEEL', 'PROMO POLISHED STEEL', 'SMALL BRUSHED NICKEL',
		'STANDARD ANODIZED BRASS', 'MEDIUM ANODIZED STEEL', '12', '9', '10:30:00', 'Ünïcode', '']
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		b := if with_null && r % 97 == 0 { '' } else { brands[int(r % u64(brands.len))] }
		sb << '${i},${b},${types[int((r >> 7) % u64(types.len))]},${(r >> 13) % 9},${(r >> 17) % 40}'
	}
	return sb.join('\n') + '\n'
}

fn fot_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fot_head(path string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$rs [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], b: [?if [= \$r.b \"\"] [then null] [else \$r.b]], t: \$r.t, s: [cast \$r.s :int], v: [cast \$r.v :int]}]]]\n"
}

fn fot_cases() map[string]string {
	return {
		// q16's shape: a distinct count desc, then two text parts and an int part
		'q16':      '[?to-array [?for [in \$x \$rs] [where [> \$x.v 3]] [= \$w \$x.v] [group-by (\$x.b, \$x.t, \$x.s)] [= \$n [\$count [\$distinct \$group/w]]]
				[order-by \$n desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]] [yield {b: [\$nth \$key 1], t: [\$nth \$key 2], s: [\$nth \$key 3], n: \$n}]]]'
		// one text key, descending
		'desc':     '[?to-array [?for [in \$x \$rs] [= \$w \$x.v] [group-by \$x.t] [order-by \$key desc] [yield {t: \$key, v: [\$sum \$group/w]}]]]'
		// a text part after an int part, ascending, the text part desc
		'int-text': '[?to-array [?for [in \$x \$rs] [= \$w \$x.v] [group-by (\$x.s, \$x.t)] [order-by [\$nth \$key 1] [\$nth \$key 2] desc] [yield {s: [\$nth \$key 1], t: [\$nth \$key 2], v: [\$sum \$group/w]}]]]'
	}
}

fn test_an_aggregate_answer_orders_a_text_key_by_its_strings() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ord-text-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fot_csv(30000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in fot_cases() {
			prog := fot_head(p) + '  ' + q + ']'
			walk := fot_eval(prog, true)
			runs := g_fused_agg_runs
			before := g_fa_ord_text_keys
			fused := fot_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_agg_runs > runs, '${name} on ${workers}: the aggregate kernels did not answer it'
			assert g_fa_ord_text_keys > before, '${name} on ${workers}: no [order-by] key was read as the key column\'s strings'
		}
	}
}

fn test_a_text_key_with_a_null_keeps_the_node_order() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-ord-text-null-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'r.csv')
	os.write_file(p, fot_csv(30000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for workers in [0, 4] {
		g_fused_workers = workers
		prog := fot_head(p) + '  ' + fot_cases()['q16'] + ']'
		walk := fot_eval(prog, true)
		fused := fot_eval(prog, false)
		assert !walk.starts_with('ERR '), walk
		assert walk == fused, 'null brand on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
	}
}
