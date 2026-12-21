module code

import os

// fused_agg_dense_test.v — cx-core-code#163 (cx pivots TPC-H, cx interpreted): a grouping by one int
// field that folds nothing (its yield reads only $key, its parts, its cast or $count) and whose
// keys lie in a narrow range is grouped in one walk over the rows, each row's group read from an
// array indexed by its key's offset from the least key: no hash, no partition, no rank pass. Each
// answer is the walker's.
//
// TPC-H q22 at SF1 on box-p (box-p-B163t6, head 00559bb7f): 17.5 ms against pandas' 12.7 (1.38x). Its
//
//   [= $buyers [?to-map [?for [in $o $orders] [group-by $o.o_custkey] [yield ($key, true)]]]]
//
// (100k customer keys in 1..150000 over 1.5 million orders) took 9.3 ms in the partitioned pass:
// each row hashed to a partition, listed, folded in a per-partition table, and the groups ranked
// back into first-appearance order.

fn fadense_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,sk,p'
	mut x := u64(163022)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// ck: 1..15000, two of three keys used (q22's o_custkey); sk: a sparse key (one in 2^40)
		ck := (r[0] % 10000) / 2 * 3 + 1 + r[0] % 2
		sk := i64(r[1] % 50) * 1099511627776 - 7
		sb << '${i + 1},${ck},${sk},${r[2] % 9000 + 100}'
	}
	return sb.join('\n') + '\n'
}

fn fadense_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_grouping_by_a_narrow_int_key_that_folds_nothing_is_grouped_by_offset() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-dense-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 153 (pres_bits, cx-core-code#273) answers a presence map before the dense grouping: off
	// here, so these cases read the dense grouping's own pass (fused_pres_bits_test.v reads 153)
	g_fa_pres_bits_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
		g_fa_kept_dense_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fadense_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], sk: [cast \$r.sk :int], p: [cast \$r.p :int]}]]]\n"
	// the dense cases: the aggregate kernels answer them by offset (g_fa_dense_runs)
	dense := {
		// q22's $buyers, read back through [$map:get]
		'q22':     '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]] [?to-array [?for [in \$k [1, 2, 3, 4, 5, 6, 7, 9000, 14999, 15000, 15001]] [yield [\$present [\$map:get \$b \$k]]]]]'
		'map-cnt': '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]'
		'ordered': '[?to-array [?for [in \$x \$o] [group-by \$x.ck] [order-by \$count desc \$key] [yield {k: \$key, n: \$count}]]]'
		// a [where] before the group-by: fl_agg_filtered applies it and hands the kernels the
		// kept rows, whose plan carries no [where] (cx-core-code#309 T8 kept_dense,
		// fused_kept_dense_test.v); with g_fa_kept_dense_off, not by offset (below)
		'where':   '[?to-array [?for [in \$x \$o] [where [> \$x.p 5000]] [group-by \$x.ck] [yield (\$key, \$count)]]]'
	}
	// not dense: a sparse key, a fold — answered as before
	other := {
		'sparse': '[?to-array [?for [in \$x \$o] [group-by \$x.sk] [yield (\$key, \$count)]]]'
		'sum':    '[?to-array [?for [in \$x \$o] [= \$q \$x.p] [group-by \$x.ck] [yield (\$key, [\$sum \$group/q])]]]'
	}
	for workers in [0, 1, 4] {
		g_fused_workers = workers
		for name, q in dense {
			prog := head + '  ' + q + ']'
			walk := fadense_eval(prog, true)
			before := g_fa_dense_runs
			fused := fadense_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fa_dense_runs > before, '${name} on ${workers}: the grouping was not grouped by offset'
		}
		for name, q in other {
			prog := head + '  ' + q + ']'
			walk := fadense_eval(prog, true)
			before := g_fa_dense_runs
			fused := fadense_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fa_dense_runs == before, '${name} on ${workers}: a grouping that is not dense was grouped by offset'
		}
		// T8's switch off: the kept rows' plan keeps the [where]'s place, as before — not by offset
		g_fa_kept_dense_off = true
		prog := head + '  ' + dense['where'] + ']'
		walk := fadense_eval(prog, true)
		before := g_fa_dense_runs
		fused := fadense_eval(prog, false)
		g_fa_kept_dense_off = false
		assert walk == fused, 'where on ${workers}, kept_dense off: ${fused.limit(160)} differs from the walker\'s'
		assert g_fa_dense_runs == before, 'where on ${workers}, kept_dense off: grouped by offset'
	}
}
