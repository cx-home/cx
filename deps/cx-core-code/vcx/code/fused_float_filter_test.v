module code

import os

// fused_float_filter_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a filtered sum
// over float columns,
//
//   [$sum [?for [in $l $li] [where [>= $l.ship "1994-01-01"]] [where [>= $l.disc 0.05e0]]
//               [where [< $l.qty 24]] [yield [* $l.price $l.disc]]]]
//
// (TPC-H q6 as the colbars kit writes it: the numbers cast :float) runs in the filtered-sum kernel
// and answers the walker's bytes: each [where] on a float field compares with a float literal or an
// int literal, the yield is a float field or the product of two, and the sum is the walker's left
// fold from 0.0 in row order. Before the fix the kernel read int and decimal columns only, and q6
// ran on the walker (1554 ms at SF1 against pandas' 34). A selection's [where] on a float field
// reads the same kernel (sf_keep_col).

fn fff_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'qty,price,disc,ship,delta'
	mut x := u64(272272)
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		delta := if i % 97 == 0 { '-0.0' } else { '${(f64(r[4] % 20001) - 10000.0) / 7.0}' }
		sb << '${r[0] % 50 + 1},${f64(r[1] % 10000000) / 100.0:.2f},0.0${r[2] % 11},199${r[3] % 5 + 2}-0${r[3] % 9 + 1}-1${r[3] % 10},${delta}'
	}
	return sb.join('\n') + '\n'
}

fn fff_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_filtered_sum_over_float_columns_runs_in_the_kernel_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-float-filter-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, fff_csv(30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], ship: \$r.ship, delta: [cast \$r.delta :float], iq: [cast \$r.qty :int]}]]]\n"
	sum_cases := {
		// q6 as the kit writes it
		'q6':          '[\$sum [?for [in \$l \$li] [where [>= \$l.ship "1994-01-01"]] [where [< \$l.ship "1995-01-01"]] [where [>= \$l.disc 0.05e0]] [where [<= \$l.disc 0.07e0]] [where [< \$l.qty 24]] [yield [* \$l.price \$l.disc]]]]'
		// one float field, negative terms and -0.0 cells, an int field's [where] beside
		'field-neg':   '[\$sum [?for [in \$l \$li] [where [> \$l.iq 10]] [where [<= \$l.delta 500.5e0]] [yield \$l.delta]]]'
		// a float field against an int literal on both sides of the range
		'int-literal': '[\$sum [?for [in \$l \$li] [where [> \$l.qty 3]] [where [< \$l.price 50000]] [yield \$l.price]]]'
		// every row kept but by the one [where]
		'wide':        '[\$sum [?for [in \$l \$li] [where [>= \$l.qty 1]] [yield [* \$l.delta \$l.disc]]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in sum_cases {
			prog := head + '  ' + q + ']'
			walk := fff_eval(prog, true)
			before := g_fused_sum_filter_runs
			fused := fff_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			assert g_fused_sum_filter_runs > before, '${name} on ${workers}: the filtered-sum kernel did not run'
		}
		// a selection's [where] on a float field: the kept rows, by the same kernel
		sel := head + '  [?to-array [?for [in \$l \$li] [where [>= \$l.disc 0.05e0]] [where [< \$l.qty 24]] [yield \$l]]]]'
		swalk := fff_eval(sel, true)
		sb := g_fused_select_runs
		sfused := fff_eval(sel, false)
		assert swalk == sfused, 'selection on ${workers}: the answers differ'
		assert g_fused_select_runs > sb, 'selection on ${workers}: no fused pass ran'
	}
	// a decimal literal against a float field stays the walker's on both sides (no ruled bridge)
	dec := head + '  [\$sum [?for [in \$l \$li] [where [>= \$l.disc 0.05]] [yield \$l.price]]]]'
	assert fff_eval(dec, true) == fff_eval(dec, false), 'decimal literal on a float field: the answers differ'
}
