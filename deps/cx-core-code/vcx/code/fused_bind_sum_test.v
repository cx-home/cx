module code

import os

// fused_bind_sum_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [$sum] of a
// comprehension whose bindings name a field or a lookup and whose later [where]s read them,
//
//   [$sum [?for [in $l $li] [where [or [= $l.mode "AIR"] [= $l.mode "AIR REG"]]]
//               [where [$present [$map:get $band $l.pk]]]
//               [= $b [$map:get $band $l.pk]] [= $q $l.qty]
//               [where [or [and [= $b "Brand#12"] [>= $q 1] [<= $q 11]] [and [= $b "Brand#23"] [>= $q 10] [<= $q 20]]]]
//               [yield [* $l.price [- 1 $l.disc]]]]]
//
// (TPC-H q19's revenue as the colbars kit writes it) runs on the columns — the selection's [where]s
// with each binding read where it is named, a text lookup compared with a quoted string, the float
// yield folded left in row order — and answers the walker's bytes on 0 and 4 workers. A binding
// read through a path, or a key the map does not hold, stays the walker's. Before the fix q19
// refused at 43:21 under CX_STRICT_FALLBACK=1 ('[?for generator filter filter filter binding
// binding filter]', no kernel took it).

fn fbs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_sum_whose_wheres_read_bindings_of_fields_and_lookups_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bind-sum-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	modes := ['AIR', 'AIR REG', 'MAIL', 'SHIP', 'TRUCK']
	mut sb := []string{cap: 30001}
	sb << 'pk,mode,qty,price,disc'
	mut x := u64(272019)
	for _ in 0 .. 30000 {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 400 + 1},${modes[r[1] % 5]},${r[2] % 50 + 1}.0,${f64(r[3] % 10000000) / 100.0:.2f},0.0${r[4] % 10}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	brands := ['Brand#12', 'Brand#23', 'Brand#34', 'Brand#45']
	mut pb := []string{cap: 401}
	pb << 'pk,brand'
	for k in 1 .. 361 {
		pb << '${k},${brands[k % 4]}'
	}
	pp := os.join_path(dir, 'part.csv')
	os.write_file(pp, pb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], mode: \$r.mode, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float]}]]]\n      [= \$p0 [\$csv:rows [\$io:open '${pp}' \"r\"]]]\n      [= \$band [?for-map [in \$r \$p0] [where [< [cast \$r.pk :int] 330]] [yield-map [cast \$r.pk :int] \$r.brand]]]\n"
	sums := {
		'q19':     '[\$sum [?for [in \$l \$li] [where [or [= \$l.mode "AIR"] [= \$l.mode "AIR REG"]]] [where [\$present [\$map:get \$band \$l.pk]]] [= \$b [\$map:get \$band \$l.pk]] [= \$q \$l.qty] [where [or [and [= \$b "Brand#12"] [>= \$q 1] [<= \$q 11]] [and [= \$b "Brand#23"] [>= \$q 10] [<= \$q 20]] [and [= \$b "Brand#34"] [>= \$q 20] [<= \$q 30]]]] [yield [* \$l.price [- 1 \$l.disc]]]]]'
		'not-eq':  '[\$sum [?for [in \$l \$li] [where [\$present [\$map:get \$band \$l.pk]]] [= \$b [\$map:get \$band \$l.pk]] [where [!= \$b "Brand#45"]] [yield \$l.price]]]'
		'field-q': '[\$sum [?for [in \$l \$li] [= \$q \$l.qty] [where [< \$q 25]] [where [= \$l.mode "MAIL"]] [yield [* \$l.price \$l.disc]]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in sums {
			prog := head + '  ' + q + ']'
			walk := fbs_eval(prog, true)
			before := g_fused_sum_filter_runs
			cbefore := compiled_hosted_runs()
			fused := fbs_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			// q19's shape runs on the columns; a smaller one may run compiled instead (the
			// differential test's rule), never on the walker
			assert g_fused_sum_filter_runs > before || (name != 'q19' && compiled_hosted_runs() > cbefore), '${name} on ${workers}: the sum kernel did not run (the bindings walked)'
		}
		// a key $band does not hold (pk >= 330): the walker's answer either way
		mp := head + '  [\$sum [?for [in \$l \$li] [= \$b [\$map:get \$band \$l.pk]] [where [= \$b "Brand#12"]] [yield \$l.price]]]]'
		assert fbs_eval(mp, true) == fbs_eval(mp, false), 'a miss on ${workers}: the answers differ'
		// a binding read through a path stays the walker's
		pp2 := head + '  [\$sum [?for [in \$l \$li] [= \$m \$l] [where [< \$m.qty 10]] [yield \$l.price]]]]'
		assert fbs_eval(pp2, true) == fbs_eval(pp2, false), 'a path on ${workers}: the answers differ'
	}
}
