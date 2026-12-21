module code

import os

// fused_part_pool_test.v — cx-core-code#309 piece 119 (part_pool): the passes of a grouping by
// partition run on the kept workers.
//
// A grouping of many groups by a text key or a wide int key (TPC-H q13's orders a customer, q15's
// revenue a supplier, q16's supplier counts, q10's and q18's keys) is grouped by partition
// (fa_intern_runs, fa_part_groups): the rows are counted and listed by partition, each partition
// folded, the groups' first rows marked, ranked and scattered to the answer's order — up to ten
// passes, each one a thread a worker made and joined (spawn … wait), while a selection's or a
// join's passes run on the workers piece 78 keeps (fw_run). box-p (arm64), kit rel-06bee9734, q13's
// query window x30 under sample (STREAMS-box-p/state/measure/sr273p/run-99150/q13.s2.sample.txt):
// 33 of the caller's 353 samples in _pthread_create itself, before any wait for a thread to start.
//
// Now each of those passes hands its ranges to the kept workers (fw_run_part): the same functions
// over the same ranges, each answer in its range's place.

// fpp_csv: `distinct` names (0: every row its own — a column that leaves its dictionary, and so
// leaves it in every chunk of every load range, cx-core-code#270 R1)
fn fpp_csv(rows int, distinct int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,name,wk,n,f'
	mut x := u64(309117)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// name: 30,000 texts, most met several times; wk: a wide int key of as many values
		k := if distinct > 0 { r % u64(distinct) } else { u64(i) }
		sb << '${i + 1},Customer#${k:09},${k * 7919 + 1000000007},${r % 100},${f64(r % 100000) / 100.0:.2f}'
	}
	return sb.join('\n') + '\n'
}

fn fpp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_partition_grouping_runs_its_passes_on_the_kept_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-part-pool-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fw_part_off = false
	}
	p := os.join_path(dir, 'o.csv')
	// 200,000 rows: four chunks
	os.write_file(p, fpp_csv(200000, 30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], name: \$r.name, wk: [cast \$r.wk :int], n: [cast \$r.n :int], f: [cast \$r.f :float]}]]]\n"
	qs := {
		'text-count': '[?to-array [?for [in \$x \$o] [group-by \$x.name] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, c: \$count}]]]'
		'text-sums':  '[?to-array [?for [in \$x \$o] [= \$v \$x.n] [= \$g \$x.f] [group-by \$x.name] [order-by \$key] [limit 60] [yield {k: \$key, c: \$count, s: [\$sum \$group/v], m: [\$max \$group/g]}]]]'
		'text-whole': '[\$count [?to-array [?for [in \$x \$o] [= \$v \$x.n] [group-by \$x.name] [yield (\$key, [\$sum \$group/v])]]]]'
		'int-sums':   '[?to-array [?for [in \$x \$o] [= \$v \$x.n] [group-by \$x.wk] [order-by \$count desc \$key] [limit 40] [yield {k: \$key, c: \$count, s: [\$sum \$group/v]}]]]'
		'int-map':    '[= \$m [?to-map [?for [in \$x \$o] [= \$g \$x.f] [group-by \$x.wk] [yield (\$key, [\$sum \$group/g])]]]] [?to-array [?for [in \$k [1000000007, 1000007926, 1237562088, 5]] [yield [\$map:get \$m \$k]]]]'
	}
	mut walks := map[string]string{}
	for name, q in qs {
		walks[name] = fpp_eval(head + '  ' + q + ']', true)
		assert !walks[name].starts_with('ERR ') && !walks[name].contains('CXER'), '${name}: ${walks[name].limit(200)}'
	}
	mut pooled := u64(0)
	for workers in [2, 4, 7] {
		g_fused_workers = workers
		for name, q in qs {
			prog := head + '  ' + q + ']'
			before := g_fw_part_runs
			fused := fpp_eval(prog, false)
			assert walks[name] == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walks[name].limit(160)}'
			pooled += g_fw_part_runs - before
			// the switch: a thread a worker a pass, as before — the same answer
			g_fw_part_off = true
			b2 := g_fw_part_runs
			off := fpp_eval(prog, false)
			g_fw_part_off = false
			assert off == fused, '${name} on ${workers}: the answers differ with the switch'
			assert g_fw_part_runs == b2, '${name} on ${workers}: the switch did not hold'
		}
	}
	// 30,000 names over 200,000 rows keep their dictionary (it pays: cx-core-code#270 slice 1), so
	// the text key of many groups folds by its dictionary code (slice 2's route, g_fa_dict_runs)
	g_fused_workers = 4
	druns := g_fa_dict_runs
	dfused := fpp_eval(head + '  ' + qs['text-count'] + ']', false)
	assert dfused == walks['text-count']
	assert g_fa_dict_runs > druns, 'the dictionary key did not fold by its code'
	// a text key that leaves its dictionary (a name a row over the same 200,000 rows: plain in
	// every chunk) takes the partition route
	pu := os.join_path(dir, 'u.csv')
	os.write_file(pu, fpp_csv(200000, 0)) or { panic(err) }
	headu := head.replace(p, pu)
	walku := fpp_eval(headu + '  ' + qs['text-sums'] + ']', true)
	assert !walku.starts_with('ERR ') && !walku.contains('CXER'), walku.limit(200)
	runs := g_fa_part_intern_runs
	before := g_fw_part_runs
	fused := fpp_eval(headu + '  ' + qs['text-sums'] + ']', false)
	assert fused == walku
	assert g_fa_part_intern_runs > runs, 'the text key was not grouped by partition'
	assert g_fw_part_runs - before >= 4, 'the partition grouping ran ${g_fw_part_runs - before} passes on the kept workers'
	assert pooled > 0
}
