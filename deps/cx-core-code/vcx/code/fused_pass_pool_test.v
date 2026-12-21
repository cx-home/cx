module code

import os

// fused_pass_pool_test.v — cx-core-code#309 piece 122 (pass_pool): a join's and a grouping's
// remaining passes run on the kept workers.
//
// After pieces 78 (the selections' and probes' passes), 119 (a grouping by partition) and 121 (a
// [?for-map]'s table), these passes still made and joined a thread a range each (spawn … wait):
// a join's right side scattered to its partitions (fj_scatter_int: fj_scatter_count,
// fj_scatter_write), each partition's table (fj_build_int, fj_build), a :left join's rows without
// a match (fj_unmatched_part); a dense grouping's least and greatest keys, its marks and its
// numbering (fa_dense_groups_par: fa_dense_minmax, fa_dense_mark, fa_dense_fill); a packed key's
// ranges (fa_pack_plan_k: fa_u32_max, fa_int_range); an ascending key's read (fa_asc_range); the
// groups' [where]s (fa_having_range); a filtered grouping's computed columns (fl_calc_range).
// box-p (arm64), kit rel-06bee9734, the query windows x30 under sample
// (STREAMS-box-p/state/measure/sr273p/run-99150/q<N>.s2.sample.txt), the caller's samples in
// _pthread_create alone, before any wait for a thread to start: fa_dense_groups_par 9 of q22's
// 201, and fj_gather_on / fl_calc_vecs / fa_pack_plan_k each a round or more of threads a query
// in q13, q15, q16 and q09.
//
// Now each hands its ranges to the kept workers (fw_run_pass): the same functions over the same
// ranges, each answer in its range's place.

fn fxp_csvs(dir string, rows int) (string, string, string) {
	mut sb := []string{cap: rows + 1}
	sb << 'id,name,wk,ck,n,f'
	// s.csv: the first 120 rows — the joins' left side (the walker reads every pair of a join's two
	// lists, so the left list is short; the passes are the right side's)
	mut ss := []string{cap: 121}
	ss << 'id,name,wk,n'
	mut x := u64(309122)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// name: 30,000 texts; wk: a wide int key of as many values (the hash join's key); ck: a
		// dense int key spread over every chunk
		k := r % 30000
		sb << '${i + 1},Customer#${k:09},${k * 7919 + 1000000007},${r % 90000 + 5},${r % 100},${f64(r % 100000) / 100.0:.2f}'
		if i < 120 {
			ss << '${i + 1},Customer#${k:09},${k * 7919 + 1000000007},${r % 100}'
		}
	}
	// the right side: 120,000 rows (three chunks), each wide key four times or not at all
	mut ys := []string{cap: 120001}
	ys << 'wk,name,e'
	for i in 0 .. 120000 {
		k := (i % 30000) * 2 + 1
		ys << '${k * 7919 + 1000000007},Customer#${k:09},${i % 977}'
	}
	px := os.join_path(dir, 'o.csv')
	py := os.join_path(dir, 'y.csv')
	ps := os.join_path(dir, 's.csv')
	os.write_file(ps, ss.join('\n') + '\n') or { panic(err) }
	os.write_file(px, sb.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py, ps
}

fn fxp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_joins_and_a_groupings_passes_run_on_the_kept_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pass-pool-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fw_pass_off = false
		g_fa_having_min = 0
	}
	// 200,000 rows: four chunks
	px, py, ps := fxp_csvs(dir, 200000)
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${px}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], name: \$r.name, wk: [cast \$r.wk :int], ck: [cast \$r.ck :int], n: [cast \$r.n :int], f: [cast \$r.f :float]}]]]\n      [= \$r1 [\$csv:rows [\$io:open '${py}' \"r\"]]]\n      [= \$y [?for [in \$r \$r1] [yield {wk: [cast \$r.wk :int], name: \$r.name, e: [cast \$r.e :int]}]]]\n      [= \$r2 [\$csv:rows [\$io:open '${ps}' \"r\"]]]\n      [= \$s [?for [in \$r \$r2] [yield {id: [cast \$r.id :int], name: \$r.name, wk: [cast \$r.wk :int], n: [cast \$r.n :int]}]]]\n"
	// [0] the program, [1] the least passes it hands the kept workers on four workers
	qs := {
		// a hash join on a wide int key held four times: the scatter's two passes, the partitions' tables
		'join-int':  ['[?let [= \$jn [?to-array [?for [in \$a \$s] [in \$b \$y] [where [= \$a.wk \$b.wk]] [yield {id: \$a.id, n: \$a.n, e: \$b.e}]]]] ({c: [\$count \$jn], n: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.n]]]], e: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.e]]]], rows: [?to-array [?for [in \$r \$jn] [where [< \$r.id 40]] [yield (\$r.id, \$r.e)]]]})]', '3']
		// a text key: each partition built from the whole side
		'join-text': ['[?let [= \$jn [?to-array [?for [in \$a \$s] [in \$b \$y] [where [= \$a.name \$b.name]] [yield {id: \$a.id, n: \$a.n, e: \$b.e}]]]] ({c: [\$count \$jn], e: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.e]]]], rows: [?to-array [?for [in \$r \$jn] [where [< \$r.id 40]] [yield (\$r.id, \$r.e)]]]})]', '1']
		// a :left join: the rows without a match, a part a worker
		'join-left': ['[?let [= \$jn [?to-array [\$join \$s \$y {on: "wk", type: :left, as: :records, suffix: "_y"}]]] ({c: [\$count \$jn], rows: [?to-array [?for [in \$r \$jn] [where [< \$r.id 30]] [yield (\$r.id, [\$map:get \$r "e"])]]]})]', '1']
		// a dense key: least and greatest, the marks, the numbering
		'dense-map': ['[= \$m [?to-map [?for [in \$x \$o] [group-by \$x.ck] [yield (\$key, \$count)]]]] [?to-array [?for [in \$k [5, 6, 7, 1000, 45000, 90004, 90005, 3]] [yield [\$map:get \$m \$k]]]]', '2']
		'dense-ord': ['[?to-array [?for [in \$x \$o] [group-by \$x.ck] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, c: \$count}]]]', '2']
		// the groups' [where]s, a range of groups a worker
		'having':    ['[?to-array [?for [in \$x \$o] [= \$v \$x.n] [group-by \$x.ck] [where [> [\$sum \$group/v] 480]] [order-by \$key] [limit 60] [yield {k: \$key, c: \$count, s: [\$sum \$group/v]}]]]', '1']
		// a key of two parts, packed: each part's range
		'pack':      ['[?to-array [?for [in \$x \$o] [= \$g \$x.f] [group-by (\$x.wk, \$x.n)] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, c: \$count, s: [\$sum \$group/g]}]]]', '0']
		// an ascending key: the read that finds it so
		'asc':       ['[?to-array [?for [in \$x \$o] [= \$g \$x.f] [group-by \$x.id] [order-by \$key desc] [limit 30] [yield {k: \$key, s: [\$sum \$group/g]}]]]', '0']
		// a filtered grouping's computed columns
		'calc':      ['[?to-array [?for [in \$x \$o] [where [>= \$x.n 20]] [= \$a [* \$x.f [- 1 [/ \$x.n 100.0e0]]]] [= \$b [* [* \$x.f 2] \$x.n]] [group-by \$x.n] [order-by \$key] [yield {k: \$key, a: [\$sum \$group/a], b: [\$sum \$group/b], c: \$count}]]]', '0']
	}
	mut walks := map[string]string{}
	for name, q in qs {
		walks[name] = fxp_eval(head + '  ' + q[0] + ']', true)
		assert !walks[name].starts_with('ERR ') && !walks[name].contains('CXER'), '${name}: ${walks[name].limit(200)}'
	}
	g_fa_having_min = 5000
	for workers in [2, 4, 7] {
		g_fused_workers = workers
		for name, q in qs {
			prog := head + '  ' + q[0] + ']'
			before := g_fw_pass_runs
			fused := fxp_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			ran := g_fw_pass_runs - before
			if workers == 4 {
				assert ran >= u64(q[1].int()), '${name} on four workers: ${ran} passes on the kept workers, ${q[1]} or more expected'
			}
			// the switch: a thread a range a pass, as before — the same answer
			g_fw_pass_off = true
			b2 := g_fw_pass_runs
			off := fxp_eval(prog, false)
			g_fw_pass_off = false
			assert off == fused, '${name} on ${workers}: the answers differ with the switch'
			assert g_fw_pass_runs == b2, '${name} on ${workers}: the switch did not hold'
		}
	}
	// one worker: no pass to hand out
	g_fused_workers = 1
	b1 := g_fw_pass_runs
	for name, q in qs {
		assert fxp_eval(head + '  ' + q[0] + ']', false) == walks[name], '${name} on one worker'
	}
	assert g_fw_pass_runs == b1, 'one worker handed ${g_fw_pass_runs - b1} passes to the kept workers'
}
