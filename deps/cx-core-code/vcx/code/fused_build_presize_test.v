module code

import os

// fused_build_presize_test.v — cx-core-code#309 piece 91 (build_presize; TPC-H q14, cx build
// --native): a hash join's integer-key partition table (fj_build_int: the right list's (key, row)
// pairs scattered into partitions, each partition's table built on a worker) started at 1,024
// slots and doubled as keys arrived, every key placed again at each doubling, when its partition
// held under 65,536 pairs — q14's part table, 200,000 keys over the workers' partitions: grow_int
// 161 of fj_build_int's 220 samples, its zero-filled tables 83 (cell box-1-cea43, query window x20,
// names per repetition, box-1 arm64). Such a partition's table is now sized once from its pair
// count (g_fj_build_presized counts them): its distinct keys are at most its pairs. The keys'
// indexes are their order of arrival, whatever the table's size, so every match is the one it
// was. g_fj_build_presize_off (CX_FUSED_BUILD_PRESIZE=0): grown from 1,024 slots, as before. The
// answers stay the walker's on 1, 4 and 5 workers.

fn fbp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 120 rows (keys 1 .. 130,000, a few twice); y: 120,000 rows over three chunks (keys 1 .. 120,000
// once, then 2,000 of them again) — the right list is the build side, its partitions under 65,536
// pairs each on more than one worker
fn fbp_csvs(dir string) (string, string) {
	mut xs := []string{cap: 121}
	xs << 'k,v1'
	mut x := u64(309091)
	for i in 0 .. 120 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		k := if i % 10 == 0 { u64(i * 7 + 1) } else { r % 130000 + 1 }
		xs << '${k},${r % 1000}.${r % 10}'
	}
	mut ys := []string{cap: 122001}
	ys << 'k,e'
	for i in 0 .. 122000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		k := if i < 120000 { i + 1 } else { (i - 120000) * 59 + 1 }
		ys << '${k},PROMO${r % 5}'
	}
	px := os.join_path(dir, 'x.csv')
	py := os.join_path(dir, 'y.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn test_a_partition_table_of_few_pairs_is_sized_once() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-build-presize-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_build_presize_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fbp_csvs(dir)
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$x [?for [in \$r [\$csv:rows [\$io:open '${px}' \"r\"]]] [yield {k: [cast \$r.k :int], v1: [cast \$r.v1 :float]}]]]\n" +
		"      [= \$y [?for [in \$r [\$csv:rows [\$io:open '${py}' \"r\"]]] [yield {k: [cast \$r.k :int], e: \$r.e}]]]\n"
	cases := {
		// the joined records, in the walker's order
		'records': [
			'[?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, v1: \$a.v1, e: \$b.e}]]]',
			'presize',
		]
		// a grouping over the join: the grouped pass's own join (fused_list_join.v), answers only
		'group':   [
			'[?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [= \$v \$a.v1] [group-by \$b.e] [order-by \$key] [yield (\$key, [\$sum \$group/v], \$count)]]]',
			'any',
		]
	}
	for name, c in cases {
		prog := head + '  ' + c[0] + ']\n'
		want := fbp_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4, 5] {
			g_fused_workers = w
			runs0 := g_fused_runs
			pre0 := g_fj_build_presized
			got := fbp_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fused_runs > runs0, '${name} workers ${w}: no fused pass took the join'
			if w > 1 && c[1] == 'presize' {
				assert g_fj_build_presized > pre0, '${name} workers ${w}: a partition table of few pairs grew from 1,024 slots'
			}
		}
		g_fj_build_presize_off = true
		g_fused_workers = 4
		pre0 := g_fj_build_presized
		got := fbp_eval(prog, false)
		g_fj_build_presize_off = false
		assert got == want, '${name} off: fused answer differs from the walker\'s'
		assert g_fj_build_presized == pre0, '${name} off: a table was sized once'
	}
}
