module code

import os

// fused_record_lookup_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a grouped
// comprehension whose key reads the fields of a record-valued lookup bound before the barrier,
//
//   [?to-array [?for [in $x $partsupp]
//     [where [$present [$map:get $parts $x.ps_partkey]]] [where [not [$present [$map:get $complained $x.ps_suppkey]]]]
//     [= $p [$map:get $parts $x.ps_partkey]] [= $s $x.ps_suppkey]
//     [group-by ($p.p_brand, $p.p_type, $p.p_size)]
//     [= $n [$count [$distinct $group/s]]]
//     [order-by $n desc [$nth $key 1] [$nth $key 2] [$nth $key 3]]
//     [yield {p_brand: [$nth $key 1], p_type: [$nth $key 2], p_size: [$nth $key 3], supplier_cnt: $n}]]]
//
// (TPC-H q16 as the colbars kit writes it: $parts maps a part key to the part's record) runs in the
// grouped pass — $p read where it is named, each $p.F a lookup of the records' field F — and
// answers the walker's bytes on 0 and 4 workers. A binding the rest reads, or a member a record
// does not hold, stays the walker's. Before the fix q16 refused at 44:26 under
// CX_STRICT_FALLBACK=1 ('[?for generator filter filter binding binding group_by binding order_by]').

fn frl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_grouping_keyed_by_the_fields_of_a_record_lookup_runs_in_the_grouped_pass() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-record-lookup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	brands := ['Brand#11', 'Brand#23', 'Brand#45', 'Brand#52']
	types := ['STANDARD BRUSHED TIN', 'MEDIUM POLISHED STEEL', 'LARGE ANODIZED COPPER', 'SMALL PLATED BRASS']
	mut x := u64(272016)
	mut pb := []string{cap: 2001}
	pb << 'pk,brand,ptype,size'
	for pk in 1 .. 2001 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		pb << '${pk},${brands[r % 4]},${types[(r >> 3) % 4]},${(r >> 7) % 12 + 1}'
	}
	mut sb := []string{cap: 20001}
	sb << 'pk,sk'
	for _ in 0 .. 20000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 2200 + 1},${(r >> 12) % 300 + 1}'
	}
	pp := os.join_path(dir, 'part.csv')
	sp := os.join_path(dir, 'ps.csv')
	os.write_file(pp, pb.join('\n') + '\n') or { panic(err) }
	os.write_file(sp, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n      [= \$part [?for [in \$r \$r0] [yield {p_partkey: [cast \$r.pk :int], p_brand: \$r.brand, p_type: \$r.ptype, p_size: [cast \$r.size :int]}]]]\n      [= \$r1 [\$csv:rows [\$io:open '${sp}' \"r\"]]]\n      [= \$ps [?for [in \$r \$r1] [yield {ps_partkey: [cast \$r.pk :int], ps_suppkey: [cast \$r.sk :int]}]]]\n      [= \$complained {7: true, 19: true, 250: true}]\n      [= \$parts [?for-map [in \$p \$part] [where [not [= \$p.p_brand \"Brand#45\"]]] [where [not [\$str:starts-with \$p.p_type \"MEDIUM POLISHED\"]]] [yield-map \$p.p_partkey \$p]]]\n"
	qs := {
		'q16':   '[?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$parts \$x.ps_partkey]]] [where [not [\$present [\$map:get \$complained \$x.ps_suppkey]]]] [= \$p [\$map:get \$parts \$x.ps_partkey]] [= \$s \$x.ps_suppkey] [group-by (\$p.p_brand, \$p.p_type, \$p.p_size)] [= \$n [\$count [\$distinct \$group/s]]] [order-by \$n desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]] [yield {p_brand: [\$nth \$key 1], p_type: [\$nth \$key 2], p_size: [\$nth \$key 3], supplier_cnt: \$n}]]]'
		'one':   '[?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$parts \$x.ps_partkey]]] [= \$p [\$map:get \$parts \$x.ps_partkey]] [group-by \$p.p_size] [yield {size: \$key, n: \$count}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		b0 := g_fused_runs
		_ := frl_eval(head + '  0]', false)
		base := g_fused_runs - b0
		for name, q in qs {
			prog := head + '  [\$string ' + q + ']]'
			walk := frl_eval(prog, true)
			before := g_fused_runs
			fused := frl_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			assert g_fused_runs - before > base, '${name} on ${workers}: the grouped pass did not run (the record lookup walked)'
		}
		// the rest reads $p: the walker's answer either way
		rp := head + '  [\$string [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$parts \$x.ps_partkey]]] [= \$p [\$map:get \$parts \$x.ps_partkey]] [group-by \$p.p_size] [yield {size: \$key, b: [\$nth \$group/p 1]}]]]]]'
		assert frl_eval(rp, true) == frl_eval(rp, false), 'rest reads on ${workers}: the answers differ'
		// a member the records do not hold: the walker's refusal either way
		mm := head + '  [\$string [?to-array [?for [in \$x \$ps] [where [\$present [\$map:get \$parts \$x.ps_partkey]]] [= \$p [\$map:get \$parts \$x.ps_partkey]] [group-by \$p.nope] [yield \$key]]]]]'
		assert frl_eval(mm, true) == frl_eval(mm, false), 'a missing member on ${workers}: the answers differ'
	}
}
