module code

import os

// fused_float_arith_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a grouped
// comprehension whose binding is float arithmetic,
//
//   [?for [in $x $partsupp] [= $v [* $x.cost $x.qty]] [group-by $x.k] [yield {k: $key, value: [$sum $group/v]}]]
//
// (TPC-H q11's value: a float field times an int field; q01/q03/q05/q10's [* $price [- 1 $disc]];
// float literals) runs in the grouped kernels and answers the walker's bytes: the fold is the
// walker's, left to right, an int prefix on the ints and every step from the first float
// operand on in f64 (an int operand widened). Before the fix the kernel's arithmetic read ints and
// decimals only, and every such comprehension ran on the walker (q11 at SF1: 867 ms of its 872).

fn ffa_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,qty,cost,price,disc,dk'
	mut x := u64(424242)
	for _ in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 300 + 1},${r[1] % 9999 + 1},${f64(r[2] % 100000) / 100.0:.2f},${f64(r[3] % 10000000) / 100.0:.2f},0.0${r[4] % 10},0.0${r[4] % 7}'
	}
	return sb.join('\n') + '\n'
}

fn ffa_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_float_arithmetic_in_a_grouped_binding_runs_in_the_kernels_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-float-arith-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'ps.csv')
	os.write_file(p, ffa_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$ps [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], qty: [cast \$r.qty :int], cost: [cast \$r.cost :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], dk: \$r.dk}]]]\n"
	fused_cases := {
		// q11: float field times int field
		'float-times-int': '[?to-array [?for [in \$x \$ps] [= \$v [* \$x.cost \$x.qty]] [group-by \$x.k] [yield {k: \$key, value: [\$sum \$group/v]}]]]'
		// q01 / q03: price times one minus discount, an int literal first
		'price-one-minus-disc': '[?to-array [?for [in \$x \$ps] [= \$v [* \$x.price [- 1 \$x.disc]]] [group-by \$x.k] [yield {k: \$key, rev: [\$sum \$group/v]}]]]'
		// a float literal, and three operands
		'float-literal': '[?to-array [?for [in \$x \$ps] [= \$v [* \$x.price [- 1.0e0 \$x.disc] [+ 1.0e0 \$x.disc]]] [group-by \$x.k] [yield {k: \$key, s: [\$sum \$group/v]}]]]'
		// an int prefix folds on the ints before the first float
		'int-prefix': '[?to-array [?for [in \$x \$ps] [= \$v [* 3 \$x.qty \$x.cost]] [group-by \$x.k] [yield {k: \$key, s: [\$sum \$group/v]}]]]'
		// a float binding read by a later binding
		'chained': '[?to-array [?for [in \$x \$ps] [= \$a [* \$x.price \$x.disc]] [= \$v [- \$a \$x.cost]] [group-by \$x.k] [yield {k: \$key, s: [\$sum \$group/v]}]]]'
	}
	// the fused runs of the load alone
	r0 := g_fused_runs
	ffa_eval(head + '  [\$count \$ps]]', false)
	load_runs := g_fused_runs - r0
	for name, q in fused_cases {
		prog := head + '  ' + q + ']'
		walk := ffa_eval(prog, true)
		before := g_fused_runs
		fused := ffa_eval(prog, false)
		assert !walk.starts_with('ERR '), '${name}: ${walk}'
		assert walk == fused, '${name}: the fused answer differs from the walker\'s'
		assert g_fused_runs - before > load_runs, '${name}: the grouped kernels did not run (${g_fused_runs - before} runs, the load alone ${load_runs})'
	}
	// a decimal with a float is the walker's refusal on both sides
	dec := head + "  [?to-array [?for [in \$x \$ps] [= \$v [* [cast \$x.dk :decimal] \$x.cost]] [group-by \$x.k] [yield {k: \$key, s: [\$sum \$group/v]}]]]]"
	assert ffa_eval(dec, true) == ffa_eval(dec, false), 'decimal times float: the answers differ'
}
