module code

import os

// fused_float_cond_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a conditional
// binding whose branches are floats,
//
//   [= $vol [* $l.price [- 1 $l.disc]]]
//   [= $br [?if [= [$map:get $nat $l.sk] "BRAZIL"] [then $vol] [else 0.00e0]]]
//   [group-by [$str:slice $l.ship 1 4]] [yield {yr: $key, share: [/ [$sum $group/br] [$sum $group/vol]]}]
//
// (TPC-H q8 as the colbars kit writes it) runs in the grouped pass and answers the walker's bytes:
// each row's column cell is the chosen branch's float as the walker's eval_if answers it, -0.0 and
// negative cells included, and a lookup miss in the condition stays the walker's. Before the fix a
// conditional's column held ints or decimals only (fl_if_vec), a float literal branch was refused
// at the plan (fl_if_of), and q8 ran on the walker (4588 ms at SF1 against pandas' 69).

fn ffc_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'qty,price,disc,ship,delta,sk'
	mut x := u64(272008)
	for i in 0 .. rows {
		mut r := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		delta := if i % 89 == 0 { '-0.0' } else { '${(f64(r[4] % 20001) - 10000.0) / 7.0}' }
		sb << '${r[0] % 50 + 1},${f64(r[1] % 10000000) / 100.0:.2f},0.0${r[2] % 11},199${r[3] % 5 + 2}-0${r[3] % 9 + 1}-1${r[3] % 10},${delta},${r[5] % 6 + 1}'
	}
	return sb.join('\n') + '\n'
}

fn ffc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_conditional_of_float_branches_runs_in_the_grouped_pass_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-float-cond-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, ffc_csv(30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$nat {1: \"BRAZIL\", 2: \"PERU\", 3: \"BRAZIL\", 4: \"CANADA\", 5: \"CHILE\"}]\n      [= \$li [?for [in \$r \$r0] [yield {qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], ship: \$r.ship, delta: [cast \$r.delta :float], iq: [cast \$r.qty :int], sk: [cast \$r.sk :int]}]]]\n"
	cases := {
		// q8 as the kit writes it (sk 6 is not in the map: the lookups this keeps all hit)
		'q8':       '[?to-array [?for [in \$l \$li] [where [< \$l.sk 6]] [= \$vol [* \$l.price [- 1 \$l.disc]]] [= \$br [?if [= [\$map:get \$nat \$l.sk] "BRAZIL"] [then \$vol] [else 0.00e0]]] [group-by [\$str:slice \$l.ship 1 4]] [order-by \$key] [yield {yr: \$key, share: [/ [\$sum \$group/br] [\$sum \$group/vol]]}]]]'
		// two float fields as the branches, -0.0 and negative cells, a field's condition
		'fields':   '[?to-array [?for [in \$l \$li] [= \$v [?if [> \$l.iq 25] [then \$l.delta] [else \$l.price]]] [group-by \$l.sk] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/v], n: \$count}]]]'
		// a float literal in the then branch, an or of text comparisons
		'lit-then': '[?to-array [?for [in \$l \$li] [= \$v [?if [or [= \$l.ship "1994-01-11"] [< \$l.ship "1993"]] [then -0.0e0] [else \$l.delta]]] [group-by \$l.sk] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/v]}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := ffc_eval(prog, true)
			fused := ffc_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused} differs from the walker\'s ${walk}'
			// the grouping is the last comprehension the program finishes: its plan record
			assert g_plan_runs.len > 0 && g_plan_runs.last().fused, '${name} on ${workers}: the grouping walked'
		}
	}
	// a float branch beside an int branch is two kinds in one column: the walker's, the same bytes
	mixed := head + '  [?to-array [?for [in \$l \$li] [= \$v [?if [> \$l.iq 25] [then \$l.price] [else 0]]] [group-by \$l.sk] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/v]}]]]]'
	assert ffc_eval(mixed, true) == ffc_eval(mixed, false), 'a float and an int branch: the answers differ'
	// a lookup miss in the condition (sk 6) stays the walker's answer
	miss := head + '  [?to-array [?for [in \$l \$li] [= \$v [?if [= [\$map:get \$nat \$l.sk] "BRAZIL"] [then \$l.price] [else 0.00e0]]] [group-by \$l.iq] [order-by \$key] [yield {k: \$key, s: [\$sum \$group/v]}]]]]'
	assert ffc_eval(miss, true) == ffc_eval(miss, false), 'a lookup miss: the answers differ'
}
