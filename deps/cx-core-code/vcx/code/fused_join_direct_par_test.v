module code

import os

// fused_join_direct_par_test.v — cx-core-code#309 piece 112 (direct_par; cx pivots TPC-H q14, cx
// build --native): a join whose right side's integer keys are dense reads them through a direct
// table (FjDirect, cx-core-code#270) that fj_direct made on the caller's thread — every
// partition's slots walked once for the keys' range and once to fill the table: for q14's
// 200,000 part keys 65 of the caller's 180 samples of q14 x20 (box-1-cea50,
// column-engine-a/next-r52, box-1 arm64), where the probe it serves took 14. With at least
// fj_direct_par_min_keys keys the two walks now run on the workers, a range of every partition's
// slots each (a key is one slot's: no two workers write one entry). Bars: the walker's bytes on
// 1 and 4 workers for keys held once, twice and spread wide, on and off (g_fj_direct_par_off)
// under a test floor of one key (g_fj_direct_par_min); g_fj_direct_par counts the tables made on
// the workers — not on one worker, when off, or for keys spread wide.

fn fjp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 30,000 rows, k in -50 .. 649 (some keys below and above every right key); y: the rows `ys`
fn fjp_csvs(dir string, tag string, ykeys []i64) (string, string) {
	mut xs := []string{cap: 30001}
	xs << 'k,a,v1'
	mut x := u64(309112)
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

fn fjp_prog(px string, py string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn],\n' +
		'     rows: [?to-array [?for [in \$r \$jn] [where [< \$r.a 300]] [yield (\$r.k, \$r.a, \$r.e)]]]})]]\n'
}

fn test_a_direct_join_table_of_many_keys_is_made_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-direct-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_direct_par_off = false
		g_fj_direct_par_min = 0
		g_fj_direct_first_off = false
	}
	// piece 115 (direct_first) off: keys held once are read from the key column, no partition
	// built — these bars read fj_direct's walks of the partitions' slots
	g_fj_direct_first_off = true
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
		px, py := fjp_csvs(dir, name, c[0])
		prog := fjp_prog(px, py)
		want := fjp_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for off in [false, true] {
			g_fj_direct_par_off = off
			for floor in [1, 0] {
				// 1: every table, a worker a key; 0: the shipped floor (these are under it)
				g_fj_direct_par_min = floor
				for w in [1, 4] {
					g_fused_workers = w
					direct0 := g_fj_direct
					par0 := g_fj_direct_par
					got := fjp_eval(prog, false)
					assert got == want, '${name} workers ${w} off ${off} floor ${floor}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
					if c[1][0] == 1 {
						assert g_fj_direct > direct0, '${name} workers ${w}: the probe hashed keys a direct table holds'
					} else {
						assert g_fj_direct == direct0, '${name} workers ${w}: a direct table for keys spread wide'
					}
					if c[1][0] == 1 && !off && floor == 1 && w == 4 {
						assert g_fj_direct_par > par0, '${name} workers ${w}: the direct table was made on the caller\'s thread'
					}
					if off || floor == 0 || w == 1 || c[1][0] == 0 {
						assert g_fj_direct_par == par0, '${name} workers ${w} off ${off} floor ${floor}: a table was made on the workers'
					}
				}
			}
		}
	}
}
