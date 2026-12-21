module code

import os

// fused_lookup_cmp_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [where] comparing
// a float-valued lookup with a float field or a number — TPC-H q17's
// [$sum [?for [in $l $lines] [where [< $l.l_quantity [$map:get $small $l.l_partkey]]] [yield $l.l_extendedprice]]]
// and q15's [where [$present [$map:get $rev $s.s_suppkey]]] [where [= [$map:get $rev $s.s_suppkey] $top]]
// as the colbars kit writes them — runs on the columns in the filtered sum and the selection and
// answers the walker's bytes on 0 and 4 workers. A key the map does not hold leaves the walker the
// comprehension (its answer or its refusal). Before the fix q15 refused at 38:26 and q17 at 39:23
// under CX_STRICT_FALLBACK=1.

fn flc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_float_lookup_compared_with_a_field_or_a_number_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lookup-cmp-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 30001}
	sb << 'pk,sk,qty,price'
	mut x := u64(272017)
	for _ in 0 .. 30000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 400 + 1},${r[1] % 60 + 1},${r[2] % 50 + 1}.0,${f64(r[3] % 10000000) / 100.0:.2f}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], qty: [cast \$r.qty :float], price: [cast \$r.price :float]}]]]\n      [= \$small [?to-map [?for [in \$l \$li] [= \$q \$l.qty] [group-by \$l.pk] [yield (\$key, [* 0.2e0 [/ [\$sum \$group/q] \$count]])]]]]\n      [= \$rev [?to-map [?for [in \$l \$li] [where [< \$l.pk 300]] [= \$v \$l.price] [group-by \$l.sk] [yield (\$key, [\$sum \$group/v])]]]]\n      [= \$top [\$max [\$map:values \$rev]]]\n"
	sums := {
		'q17':     '[\$sum [?for [in \$l \$li] [where [< \$l.qty [\$map:get \$small \$l.pk]]] [yield \$l.price]]]'
		'q17-rev': '[\$sum [?for [in \$l \$li] [where [>= [\$map:get \$small \$l.pk] \$l.qty]] [where [> \$l.price 50000.0e0]] [yield \$l.price]]]'
	}
	sels := {
		'q15':     '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$rev \$l.sk]]] [where [= [\$map:get \$rev \$l.sk] \$top]] [yield \$l.pk]]]'
		'lit':     '[\$count [?to-array [?for [in \$l \$li] [where [> [\$map:get \$small \$l.pk] 4.0e0]] [yield \$l]]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in sums {
			prog := head + '  ' + q + ']'
			walk := flc_eval(prog, true)
			before := g_fused_sum_filter_runs
			fused := flc_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			assert g_fused_sum_filter_runs > before, '${name} on ${workers}: the filtered-sum kernel did not run (the lookup comparison walked)'
		}
		for name, q in sels {
			prog := head + '  ' + q + ']'
			walk := flc_eval(prog, true)
			before := g_fused_select_runs
			fused := flc_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the answers differ'
			assert g_fused_select_runs > before, '${name} on ${workers}: no fused pass ran (the lookup comparison walked)'
		}
		// a key $rev does not hold (pk >= 300's suppliers may be missing): the walker's either way
		mp := head + '  [?to-array [?for [in \$l \$li] [where [> \$l.pk 390]] [where [< [\$map:get \$rev \$l.pk] 1.0e9]] [yield \$l.pk]]]]'
		assert flc_eval(mp, true) == flc_eval(mp, false), 'a miss on ${workers}: the answers differ'
	}
}
