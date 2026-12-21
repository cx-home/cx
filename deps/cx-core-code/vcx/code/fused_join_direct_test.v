module code

import os

// fused_join_direct_test.v — cx-core-code#270 (H2O join j1 / j2 at 1 core): a join whose right
// side's integer keys are few and dense (H2O's small and medium tables: id1 1 .. 9, id2 1 .. 9,999)
// probes a direct table — entry k - lo the key's partition and index (or its one row) — where it
// hashed each left row's key and walked the partition's open-addressed slots. The probe of j2's
// 10 million left rows was ~46 % of the query's samples at 1 worker (box-p-pc270k). Keys spread
// wide (the range more than four slots a key) or many keep the hash table. No answer changes:
// the matches are the same rows in the same order.

fn fjd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 30,000 rows, k in -50 .. 649 (some keys below and above every right key); y: the rows `ys`
fn fjd_csvs(dir string, tag string, ykeys []i64) (string, string) {
	mut xs := []string{cap: 30001}
	xs << 'k,a,v1'
	mut x := u64(270031)
	for i in 0 .. 30000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		xs << '${i64(r % 700) - 50},${i},${r % 1000}.${r % 100:02}'
	}
	mut ys := []string{cap: ykeys.len + 1}
	ys << 'k,e,v2'
	for i, k in ykeys {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << '${k},y${i},${r % 500}.${r % 10}'
	}
	px := os.join_path(dir, 'x-${tag}.csv')
	py := os.join_path(dir, 'y-${tag}.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn fjd_prog(px string, py string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn],\n' +
		'     rows: [?to-array [?for [in \$r \$jn] [where [< \$r.a 300]] [yield (\$r.k, \$r.a, \$r.e)]]]})]]\n'
}

fn test_a_join_on_few_dense_integer_keys_probes_a_direct_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-direct-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	mut uniq := []i64{}
	for k in 1 .. 601 {
		if k % 3 != 0 {
			uniq << k
		}
	}
	mut dup := []i64{}
	for k in 0 .. 400 {
		dup << i64(k % 200) - 20 // each key -20 .. 179 twice, a negative low end
	}
	mut sparse := []i64{}
	for k in 0 .. 300 {
		sparse << i64(k) * 100003 + 7 // range ~3e7 for 300 keys: the hash table
	}
	sparse << 12
	sparse << 40
	cases := {
		'uniq':   [uniq, [i64(1)]]
		'dup':    [dup, [i64(1)]]
		'sparse': [sparse, [i64(0)]]
	}
	for name, c in cases {
		px, py := fjd_csvs(dir, name, c[0])
		prog := fjd_prog(px, py)
		want := fjd_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			direct0 := g_fj_direct
			got := fjd_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fused_runs > runs0, '${name} workers ${w}: no fused pass took the join'
			if c[1][0] == 1 {
				assert g_fj_direct > direct0, '${name} workers ${w}: the probe hashed keys a direct table holds'
			} else {
				assert g_fj_direct == direct0, '${name} workers ${w}: a direct table for keys spread wide'
			}
		}
	}
}
