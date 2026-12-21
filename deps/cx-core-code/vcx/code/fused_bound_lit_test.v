module code

import os

// fused_bound_lit_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a [where] comparing
// a float field with a name bound outside the comprehension to a number,
//
//   [= $mean [/ [$sum $pos] [$count $pos]]]
//   [?for [in $c $cand] [where [> $c.c_acctbal $mean]] … [group-by …] …]
//
// (TPC-H q22 as the colbars kit writes it) reads the number once as the comparison's literal and
// runs on the columns — in the selection and in the grouped pass's kept rows — answering the
// walker's bytes on 0 and 4 workers: a float and an int value, every operator. A name holding a
// text, or NaN, stays the walker's. Before the fix q22 refused at 40:26 under CX_STRICT_FALLBACK=1.

fn fbl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_float_field_against_a_bound_number_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-bound-lit-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 30001}
	sb << 'ck,phone,bal'
	mut x := u64(272022)
	for i in 0 .. 30000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${i + 1},${r[0] % 25 + 10}-${r[1] % 900 + 100},${f64(i64(r[2] % 1100000) - 100000) / 100.0:.2f}'
	}
	p := os.join_path(dir, 'cust.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$cand [?for [in \$r \$r0] [yield {c_custkey: [cast \$r.ck :int], c_phone: \$r.phone, c_acctbal: [cast \$r.bal :float]}]]]\n      [= \$pos [?to-array [?for [in \$c \$cand] [where [> \$c.c_acctbal 0.00e0]] [yield \$c.c_acctbal]]]]\n      [= \$mean [/ [\$sum \$pos] [\$count \$pos]]]\n      [= \$ival 2500]\n"
	sels := {
		'sel-gt-mean': '[\$count [?to-array [?for [in \$c \$cand] [where [> \$c.c_acctbal \$mean]] [yield \$c]]]]'
		'sel-le-int':  '[?to-array [?for [in \$c \$cand] [where [<= \$c.c_acctbal \$ival]] [where [> \$c.c_acctbal 2400]] [yield \$c.c_custkey]]]'
		'sel-eq-int':  '[?to-array [?for [in \$c \$cand] [where [!= \$c.c_acctbal \$ival]] [where [< \$c.c_acctbal -990.0e0]] [yield \$c.c_custkey]]]'
	}
	grouped := '[?to-array [?for [in \$c \$cand] [where [> \$c.c_acctbal \$mean]] [= \$b \$c.c_acctbal] [group-by [\$str:slice \$c.c_phone 1 2]] [order-by \$key] [yield {cntrycode: \$key, numcust: \$count, totacctbal: [\$sum \$group/b]}]]]'
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in sels {
			prog := head + '  ' + q + ']'
			walk := fbl_eval(prog, true)
			before := g_fused_select_runs
			fused := fbl_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
			assert g_fused_select_runs > before, '${name} on ${workers}: no fused pass ran (the bound number walked)'
		}
		gp := head + '  ' + grouped + ']'
		gw := fbl_eval(gp, true)
		g0 := g_fused_runs
		gf := fbl_eval(gp, false)
		gn := g_fused_runs - g0
		assert !gw.starts_with('ERR '), 'q22: ${gw}'
		assert gw == gf, 'q22 on ${workers}: the answers differ'
		// the same program with a literal in place of $mean: as many passes on the columns
		lp := head + '  ' + grouped.replace('\$mean', '4000.0e0') + ']'
		l0 := g_fused_runs
		fbl_eval(lp, false)
		assert gn == g_fused_runs - l0, 'q22 on ${workers}: ${gn} fused passes against the literal\'s ${g_fused_runs - l0} (the grouped pass walked)'
	}
	// a name holding a text: the walker's (its comparison is its own)
	tprog := head + "  [?let [= \$t \"x\"] [?to-array [?for [in \$c \$cand] [where [> \$c.c_custkey 29990]] [where [!= \$c.c_phone \$t]] [yield \$c.c_custkey]]]]]"
	assert fbl_eval(tprog, true) == fbl_eval(tprog, false), 'a text name: the answers differ'
}
