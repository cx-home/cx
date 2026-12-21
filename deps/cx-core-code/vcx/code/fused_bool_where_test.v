module code

import os

// fused_bool_where_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [where] that is a
// bool field of the record,
//
//   [= $promo [$sum [?for [in $r $sep] [where $r.promo] [yield $r.rev]]]]
//
// (TPC-H q14 as the colbars kit writes it: $sep's promo the [$str:starts-with] the selection
// computed, a bool column) runs in the filtered-sum kernel, and in a selection, as a column read:
// the rows whose cell is true (or, under [not …], false) — and answers the walker's bytes. Before
// the fix no kernel read a bool column and q14 refused at 42:23 under CX_STRICT_FALLBACK=1.

fn fbw_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_bool_field_where_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bool-where-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 30001}
	sb << 'price,disc,ptype,ship,flag'
	kinds := ['PROMO BURNISHED', 'STANDARD BRASS', 'PROMO PLATED', 'SMALL TIN', 'LARGE STEEL']
	mut x := u64(272276)
	for i in 0 .. 30000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${f64(r[0] % 10000000) / 100.0:.2f},0.0${r[1] % 11},${kinds[r[2] % 5]},1995-0${r[3] % 9 + 1}-1${r[3] % 10},${r[1] % 3 == 0}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$j [?for [in \$r \$r0] [yield {d: \$r.ship, price: [cast \$r.price :float], disc: [cast \$r.disc :float], type: \$r.ptype, flag: [= \$r.flag \"true\"]}]]]\n      [= \$sep [?to-array [?for [in \$r \$j] [where [>= \$r.d \"1995-03-01\"]] [where [< \$r.d \"1995-08-01\"]] [yield {rev: [* \$r.price [- 1 \$r.disc]], promo: [\$str:starts-with \$r.type \"PROMO\"]}]]]]\n"
	sums := {
		'q14-promo': '[\$sum [?for [in \$r \$sep] [where \$r.promo] [yield \$r.rev]]]'
		'not-promo': '[\$sum [?for [in \$r \$sep] [where [not \$r.promo]] [yield \$r.rev]]]'
		'flag-and':  '[\$sum [?for [in \$r \$j] [where \$r.flag] [where [>= \$r.disc 0.05e0]] [yield \$r.price]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in sums {
			prog := head + '  ' + q + ']'
			walk := fbw_eval(prog, true)
			before := g_fused_sum_filter_runs
			fused := fbw_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			assert g_fused_sum_filter_runs > before, '${name} on ${workers}: the filtered-sum kernel did not run'
		}
		sel := head + '  [?to-array [?for [in \$r \$j] [where [not \$r.flag]] [where [< \$r.price 50000.0e0]] [yield \$r]]]]'
		swalk := fbw_eval(sel, true)
		sb0 := g_fused_select_runs
		sfused := fbw_eval(sel, false)
		assert swalk == sfused, 'selection on ${workers}: the answers differ'
		assert g_fused_select_runs > sb0, 'selection on ${workers}: no fused pass ran'
	}
}
