module code

import os

// fused_pair_probe_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a grouped
// comprehension whose [where]s probe a map by a compound key and compare a field with arithmetic
// over that map's float value,
//
//   [?to-map [?for [in $x $partsupp]
//              [where [$present [$map:get $shipped ($x.ps_partkey, $x.ps_suppkey)]]]
//              [where [> $x.ps_availqty [* 0.5e0 [$map:get $shipped ($x.ps_partkey, $x.ps_suppkey)]]]]
//              [group-by $x.ps_suppkey] [yield ($key, true)]]]
//
// (TPC-H q20's holders as the colbars kit writes them) runs in the grouped pass — the probe a
// comparison that keeps the rows whose lookup holds a value, the ordered comparison of an int
// with a float read as the walker's numbers — and answers the walker's bytes on 0 and 4 workers. A
// key the map does not hold past the probe stays the walker's. Before the fix q20 refused at 44:28
// under CX_STRICT_FALLBACK=1 ('[?for generator filter filter group_by]', no kernel took it).

fn fpp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_compound_key_probe_and_a_comparison_with_float_arithmetic_run_in_the_grouped_pass() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pair-probe-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut x := u64(272020)
	mut lb := []string{cap: 30001}
	lb << 'pk,sk,qty'
	for _ in 0 .. 30000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		lb << '${r[0] % 200 + 1},${r[1] % 40 + 1},${r[2] % 50 + 1}.0'
	}
	mut pb := []string{cap: 8001}
	pb << 'pk,sk,avail'
	for pk in 1 .. 201 {
		for sk in 1 .. 41 {
			x = x * 6364136223846793005 + 1442695040888963407
			pb << '${pk},${sk},${(x >> 33) % 400}'
		}
	}
	lp := os.join_path(dir, 'li.csv')
	pp := os.join_path(dir, 'ps.csv')
	os.write_file(lp, lb.join('\n') + '\n') or { panic(err) }
	os.write_file(pp, pb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${lp}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], qty: [cast \$r.qty :float]}]]]\n      [= \$r1 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n      [= \$ps [?for [in \$r \$r1] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], avail: [cast \$r.avail :int]}]]]\n      [= \$shipped [?to-map [?for [in \$l \$li] [where [< \$l.pk 150]] [= \$q \$l.qty] [group-by (\$l.pk, \$l.sk)] [yield (\$key, [\$sum \$group/q])]]]]\n"
	qs := {
		'q20':  '[?to-map [?for [in \$x \$ps] [where [\$present [\$map:get \$shipped (\$x.pk, \$x.sk)]]] [where [> \$x.avail [* 0.5e0 [\$map:get \$shipped (\$x.pk, \$x.sk)]]]] [group-by \$x.sk] [yield (\$key, true)]]]'
		'le':   '[?to-map [?for [in \$x \$ps] [where [\$present [\$map:get \$shipped (\$x.pk, \$x.sk)]]] [where [<= [\$map:get \$shipped (\$x.pk, \$x.sk)] \$x.avail]] [group-by \$x.sk] [yield (\$key, \$count)]]]'
		'not':  '[?to-map [?for [in \$x \$ps] [where [not [\$present [\$map:get \$shipped (\$x.pk, \$x.sk)]]]] [group-by \$x.pk] [yield (\$key, \$count)]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		// the fused passes the head itself runs ($shipped's grouping, the loads)
		b0 := g_fused_runs
		_ := fpp_eval(head + '  0]', false)
		base := g_fused_runs - b0
		for name, q in qs {
			prog := head + '  [\$string ' + q + ']]'
			walk := fpp_eval(prog, true)
			before := g_fused_runs
			fused := fpp_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			assert g_fused_runs - before > base, '${name} on ${workers}: the grouped pass did not run (the probe walked)'
		}
		// past the probe, a key the map does not hold (pk >= 150): the walker's answer either way
		mp := head + '  [\$string [?to-map [?for [in \$x \$ps] [where [> \$x.avail [* 0.5e0 [\$map:get \$shipped (\$x.pk, \$x.sk)]]]] [group-by \$x.sk] [yield (\$key, true)]]]]]'
		assert fpp_eval(mp, true) == fpp_eval(mp, false), 'a miss on ${workers}: the answers differ'
	}
}
