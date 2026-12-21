module code

import os

// fused_dense_par_test.v — cx-core-code#309 (the column engine for cx pivots): a grouping by one
// narrow int key that folds nothing (fused_agg_dense.v) over many rows is grouped on the workers.
//
// TPC-H q4's
//
//   [= $late [?to-map [?for [in $l $li] [where [< $l.l_commitdate $l.l_receiptdate]]
//                       [group-by $l.l_orderkey] [yield ($key, true)]]]]
//
// groups 3.8 million kept rows into 1.4 million order keys. fa_dense_groups walked them on one
// thread behind a -1 fill of its 6-million-offset array: 36 of the 60 ms of q4's span (cx build
// --native, box-2 arm64, 1 ms samples, core 387ca389). On the workers each key's first row and count
// are marked by the worker that owns the key's offset range, and the groups are numbered in
// first-appearance order by a count and a fill over the rows' ranges: the same groups, the same
// order, the same counts, whatever the worker count.

fn fdpar_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,lk'
	mut x := u64(309004)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// ck: keys scattered over 1..60000, most of them met many times, some never; lk: q4's
		// shape, runs of 1-7 rows a key, ascending, with gaps
		ck := (r % 40000) / 2 * 3 + 1 + r % 2
		lk := i64(i / 4) * 3 + i64((i / 4) % 5)
		sb << '${i + 1},${ck},${lk}'
	}
	return sb.join('\n') + '\n'
}

fn fdpar_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_dense_grouping_over_many_rows_is_grouped_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dense-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 153 (pres_bits, cx-core-code#273) answers a presence map before the dense grouping: off
	// here, so these cases read the dense grouping's own pass (fused_pres_bits_test.v reads 153)
	g_fa_pres_bits_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 150,000 rows: three chunks, past the two-chunk floor of the workers' pass
	os.write_file(p, fdpar_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], lk: [cast \$r.lk :int]}]]]\n"
	qs := {
		// q4's $late, read back through [$map:get] and whole (the entries in first-appearance order)
		'pres':    '[= \$b [?to-map [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, true)]]]] [?to-array [?for [in \$k [0, 1, 2, 3, 4, 7, 8, 112499, 112500, 112503, 200000]] [yield [\$present [\$map:get \$b \$k]]]]]'
		'map-cnt': '[?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]'
		'ordered': '[?to-array [?for [in \$x \$o] [group-by \$x.ck] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, n: \$count}]]]'
		'runs':    '[?to-array [?for [in \$x \$o] [group-by \$x.lk] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, n: \$count}]]]'
		'whole':   '[\$count [?to-array [?for [in \$x \$o] [group-by \$x.lk] [yield (\$key, \$count)]]]]'
	}
	mut walks := map[string]string{}
	for name, q in qs {
		walk := fdpar_eval(head + '  ' + q + ']', true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		walks[name] = walk
	}
	for workers in [1, 2, 3, 4] {
		g_fused_workers = workers
		for name, q in qs {
			prog := head + '  ' + q + ']'
			runs := g_fa_dense_runs
			par := g_fa_dense_par
			fused := fdpar_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			assert g_fa_dense_runs > runs, '${name} on ${workers}: the grouping was not grouped by offset'
			if workers > 1 {
				assert g_fa_dense_par > par, '${name} on ${workers}: no dense grouping was grouped on the workers'
			} else {
				assert g_fa_dense_par == par, '${name} on one worker: a dense grouping was grouped on workers'
			}
		}
	}
}

// the marks and the numbering alone, against the one-thread walk: every worker count answers the
// same groups (first rows, counts, keys) in the same order
fn test_the_workers_dense_groups_are_the_one_thread_walks() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-dense-par2-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	// piece 153 (pres_bits, cx-core-code#273) answers a presence map before the dense grouping: off
	// here, so these cases read the dense grouping's own pass (fused_pres_bits_test.v reads 153)
	g_fa_pres_bits_off = true
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_pres_bits_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fdpar_csv(150000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// the answer's entries in order carry each group's key and count: the whole map as text
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ck: [cast \$r.ck :int]}]]]\n  [?to-array [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]]"
	g_fused_workers = 1
	one := fdpar_eval(prog, false)
	assert !one.starts_with('ERR ') && !one.contains('CXER'), one.limit(200)
	for workers in [2, 3, 4, 7] {
		g_fused_workers = workers
		par := g_fa_dense_par
		got := fdpar_eval(prog, false)
		assert got == one, 'on ${workers} workers the groups differ from the one-thread walk\'s'
		assert g_fa_dense_par > par, 'on ${workers}: no dense grouping was grouped on the workers'
	}
}
