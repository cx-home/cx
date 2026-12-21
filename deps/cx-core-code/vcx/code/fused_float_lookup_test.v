module code

import os

// fused_float_lookup_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a lookup whose map
// holds floats, read in float arithmetic,
//
//   [where [$present [$map:get $green $l.pk]]]
//   [= $amt [- [* $l.price [- 1 $l.disc]] [* [$map:get $cost ($l.pk, $l.sk)] $l.qty]]]
//   [group-by $l.sk] [yield {sk: $key, profit: [$sum $group/amt]}]
//
// (TPC-H q9 as the colbars kit writes it: ps_supplycost cast :float, keyed by part and supplier)
// runs in the grouped pass and answers the walker's bytes: the table holds each key's float as the
// first entry answers it, the arithmetic folds as the walker's float lane, and a row the [where]s
// drop may miss the table (only a kept row's miss is the walker's). Before the fix a lookup table
// held ints, decimals or texts only (fl_lookup_table), and q9 ran on the walker (10141 ms at SF1
// against pandas' 175).

fn ffl_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'pk,sk,price,disc,qty'
	mut x := u64(272009)
	for _ in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 400 + 1},${r[1] % 7 + 1},${f64(r[2] % 10000000) / 100.0:.2f},0.0${r[3] % 11},${r[4] % 50 + 1}'
	}
	return sb.join('\n') + '\n'
}

fn ffl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_lookup_of_float_values_in_float_arithmetic_runs_in_the_grouped_pass_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-float-lookup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, ffl_csv(30000)) or { panic(err) }
	// the cost table: every (pk, sk) of an even pk, a float with -0.0 and negative values
	mut ps := []string{}
	ps << 'pk,sk,cost'
	for pk in 1 .. 401 {
		if pk % 2 == 1 {
			continue
		}
		for sk in 1 .. 8 {
			c := if pk % 50 == 0 && sk == 3 { '-0.0' } else { '${f64((pk * 37 + sk * 101) % 100000 - 3000) / 100.0}' }
			ps << '${pk},${sk},${c}'
		}
	}
	q := os.join_path(dir, 'ps.csv')
	os.write_file(q, ps.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$r1 [\$csv:rows [\$io:open '${q}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], price: [cast \$r.price :float], disc: [cast \$r.disc :float], qty: [cast \$r.qty :float]}]]]\n      [= \$pss [?for [in \$r \$r1] [yield {pk: [cast \$r.pk :int], sk: [cast \$r.sk :int], cost: [cast \$r.cost :float]}]]]\n      [= \$green [?for-map [in \$x \$pss] [where [= \$x.sk 1]] [yield-map \$x.pk true]]]\n      [= \$cost [?for-map [in \$x \$pss] [yield-map (\$x.pk, \$x.sk) \$x.cost]]]\n      [= \$cone [?for-map [in \$x \$pss] [where [= \$x.sk 3]] [yield-map \$x.pk \$x.cost]]]\n"
	cases := {
		// q9 as the kit writes it: a tuple-keyed float lookup times a float field, under a [where]
		// whose dropped rows miss the table
		'q9':     '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$green \$l.pk]]] [= \$amt [- [* \$l.price [- 1 \$l.disc]] [* [\$map:get \$cost (\$l.pk, \$l.sk)] \$l.qty]]] [group-by \$l.sk] [order-by \$key] [yield {sk: \$key, profit: [\$sum \$group/amt]}]]]'
		// a one-key float lookup bound as it is, summed per group
		'one-key': '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$green \$l.pk]]] [= \$c [\$map:get \$cone \$l.pk]] [group-by \$l.sk] [order-by \$key] [yield {sk: \$key, c: [\$sum \$group/c], n: \$count}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, cq in cases {
			prog := head + '  ' + cq + ']'
			walk := ffl_eval(prog, true)
			fused := ffl_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(120)} differs from the walker\'s ${walk.limit(120)}'
			// the grouping is the last comprehension the program finishes: its plan record
			assert g_plan_runs.len > 0 && g_plan_runs.last().fused, '${name} on ${workers}: the grouping walked'
		}
	}
	// a kept row that misses the table (an odd pk) is the walker's answer, the same bytes
	miss := head + '  [?to-array [?for [in \$l \$li] [= \$amt [* [\$map:get \$cost (\$l.pk, \$l.sk)] \$l.qty]] [group-by \$l.sk] [yield {sk: \$key, s: [\$sum \$group/amt]}]]]]'
	assert ffl_eval(miss, true) == ffl_eval(miss, false), 'a kept row missing the table: the answers differ'
}
