module code

import os

// fused_dense_scatter_test.v — cx-core-code#309 piece 118 (dense_scatter): a dense grouping whose
// keys are spread over every chunk marks them from one read of the rows.
//
// TPC-H q22's
//
//   [= $buyers [?to-map [?for [in $o $orders] [group-by $o.o_custkey] [yield ($key, true)]]]]
//
// groups 1.5 million orders into 100,000 customer keys on the workers (fa_dense_groups_par): the
// keys' offsets are cut into a range a worker, and each worker walks the rows of every chunk whose
// keys reach its range (fa_dense_mark). An order key's chunks reach one range in nw; a customer
// key's reach them all, so every worker read every row — box-p (arm64), kit rel-06bee9734, q22's
// query window x30 under sample (STREAMS-box-p/state/measure/sr273p/run-99150/q22.s2.sample.txt):
// fa_dense_mark 505 samples on the workers, the caller in fa_dense_groups_par for 55 of its 201.
//
// Now, when the chunks' key ranges say the workers would read more than half again the rows, each
// worker reads its own chunks once and hands every row's (offset, row) to the range that owns the
// offset, and each range's worker marks its offsets from those in row order
// (fa_dense_scatter_marks): the same first rows and counts, the same groups in the same order.

fn fdsc_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,lk'
	mut x := u64(309116)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// ck: keys scattered over 1..60000, most of them met many times, some never (every chunk
		// holds the whole range); lk: runs of four rows a key, ascending, with gaps (a chunk holds
		// its own part of the range)
		ck := (r % 40000) / 2 * 3 + 1 + r % 2
		lk := i64(i / 4) * 3 + i64((i / 4) % 5)
		sb << '${i + 1},${ck},${lk}'
	}
	return sb.join('\n') + '\n'
}

fn fdsc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_dense_grouping_of_spread_keys_marks_them_from_one_read() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dense-scatter-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 153 (pres_bits, cx-core-code#273) answers a presence map before the dense grouping: off
	// here, so these cases read the dense grouping's own pass (fused_pres_bits_test.v reads 153)
	g_fa_pres_bits_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
		g_fa_dense_scatter_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 400,000 rows: eight chunks
	os.write_file(p, fdsc_csv(400000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], lk: [cast \$r.lk :int]}]]]\n"
	// spread keys (ck): q22's $buyers read back and whole, the counts, an ordered top
	spread := {
		'pres':    '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, true)]]]] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 8, 59998, 59999, 60000, 200000]] [yield [\$present [\$map:get \$b \$k]]]]]'
		'map-cnt': '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]'
		'ordered': '[?to-array [?for [in \$x \$o] [group-by \$x.ck] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, n: \$count}]]]'
		'whole':   '[?to-array [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]'
	}
	// keys in runs (lk): each range's worker reads its own chunks, as before
	runs := {
		'runs':      '[?to-array [?for [in \$x \$o] [group-by \$x.lk] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, n: \$count}]]]'
		'runs-pres': '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, true)]]]] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 8, 299999, 300000, 300003]] [yield [\$present [\$map:get \$b \$k]]]]]'
	}
	mut walks := map[string]string{}
	for name, q in spread {
		walks[name] = fdsc_eval(head + '  ' + q + ']', true)
		assert !walks[name].starts_with('ERR ') && !walks[name].contains('CXER'), '${name}: ${walks[name].limit(200)}'
	}
	for name, q in runs {
		walks[name] = fdsc_eval(head + '  ' + q + ']', true)
		assert !walks[name].starts_with('ERR ') && !walks[name].contains('CXER'), '${name}: ${walks[name].limit(200)}'
	}
	for workers in [2, 3, 4, 7] {
		g_fused_workers = workers
		for name, q in spread {
			prog := head + '  ' + q + ']'
			par := g_fa_dense_par
			sc := g_fa_dense_scatter
			fused := fdsc_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			assert g_fa_dense_par > par, '${name} on ${workers}: no dense grouping was grouped on the workers'
			assert g_fa_dense_scatter > sc, '${name} on ${workers}: the spread keys were marked by a read of every row a worker'
			// the switch: the marks as before, the same answer
			g_fa_dense_scatter_off = true
			sc2 := g_fa_dense_scatter
			off := fdsc_eval(prog, false)
			g_fa_dense_scatter_off = false
			assert off == fused, '${name} on ${workers}: the answers differ with the switch'
			assert g_fa_dense_scatter == sc2, '${name} on ${workers}: the switch did not hold'
		}
	}
	// keys in runs on two workers of eight chunks: at most one chunk is read twice
	g_fused_workers = 2
	for name, q in runs {
		par := g_fa_dense_par
		sc := g_fa_dense_scatter
		fused := fdsc_eval(head + '  ' + q + ']', false)
		assert walks[name] == fused, '${name}: the fused answer differs from the walker\'s'
		assert g_fa_dense_par > par, '${name}: no dense grouping was grouped on the workers'
		assert g_fa_dense_scatter == sc, '${name}: keys in runs were scattered'
	}
}
