module code

import os

// fused_join_direct_first_test.v — cx-core-code#309 piece 115 (direct_first; cx pivots TPC-H q14,
// cx build --native): a join whose right side's integer keys are dense read them through a direct
// table (FjDirect) that fj_direct made from the partitions' hash tables — the right side's pairs
// scattered into partitions, each partition's table built (its slots zero-filled), then both walks
// of every partition's slots: for q14's 200,000 part keys, 45 of the caller's 116 samples of q14
// x20 (box-1-cea59, column-engine-a/ready-r55's pieces, box-1 arm64), where the probe it serves took
// 11. When the right side's keys are each held by one row and dense, the direct table is now made
// from the key column itself (a row's entry is that row + 1, as a uniq partition's slot answers),
// and no partition is built. Bars: the walker's bytes on 1 and 4 workers for keys held once, twice
// and spread wide, on and off (g_fj_direct_first_off), the range and the fill on the workers under
// a test floor of one key (g_fj_direct_par_min); g_fj_direct_first counts the tables made
// from the key column — only for keys held once and dense, never when off.

fn fjf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 30,000 rows, k in -50 .. 649 (some keys below and above every right key); y: the rows `ykeys`
fn fjf_csvs(dir string, tag string, ykeys []i64) (string, string) {
	mut xs := []string{cap: 30001}
	xs << 'k,a,v1'
	mut x := u64(309115)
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

fn fjf_prog(px string, py string) string {
	return
		"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn],\n' + '     rows: [?to-array [?for [in \$r \$jn] [where [< \$r.a 300]] [yield (\$r.k, \$r.a, \$r.e)]]]})]]\n'
}

fn test_a_direct_join_table_of_keys_held_once_is_made_from_the_key_column() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-direct-first-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_direct_first_off = false
		g_fj_direct_par_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	mut uniq := []i64{}
	for k in 1 .. 601 {
		if k % 3 != 0 {
			uniq << 601 - k // held once, descending: a row's entry is not its key's order
		}
	}
	mut dup := []i64{}
	for k in 0 .. 400 {
		dup << i64(k % 200) - 20 // each key -20 .. 179 twice, a negative low end
	}
	mut late := []i64{}
	for k in 0 .. 300 {
		late << i64(k) + 5
	}
	late << 150 // one key held twice, by the last row: every entry written before it is seen
	mut sparse := []i64{}
	for k in 0 .. 300 {
		sparse << i64(k) * 100003 + 7 // range ~3e7 for 300 keys: the hash table
	}
	sparse << 12
	sparse << 40
	// [the keys, [direct table expected, made from the key column expected]]
	cases := {
		'uniq':   [uniq, [i64(1), 1]]
		'dup':    [dup, [i64(1), 0]]
		'late':   [late, [i64(1), 0]]
		'sparse': [sparse, [i64(0), 0]]
	}
	for name, c in cases {
		px, py := fjf_csvs(dir, name, c[0])
		prog := fjf_prog(px, py)
		want := fjf_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for off in [false, true] {
			g_fj_direct_first_off = off
			for wf in [1, 4, 5] {
				// 5: four workers under a test floor of one key (the range and the fill on the workers)
				w := if wf == 5 { 4 } else { wf }
				g_fused_workers = w
				g_fj_direct_par_min = if wf == 5 { 1 } else { 0 }
				direct0 := g_fj_direct
				first0 := g_fj_direct_first
				got := fjf_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
				if c[1][0] == 1 {
					assert g_fj_direct > direct0, '${name} workers ${w} off ${off}: the probe hashed keys a direct table holds'
				} else {
					assert g_fj_direct == direct0, '${name} workers ${w}: a direct table for keys spread wide'
				}
				if c[1][1] == 1 && !off {
					assert g_fj_direct_first > first0, '${name} workers ${w}: the right side\'s partitions were built for keys held once'
				} else {
					assert g_fj_direct_first == first0, '${name} workers ${w} off ${off}: a table made from the key column'
				}
			}
		}
	}
}

// cx-core-code#270 (H2O j5, cx build --native): a right side of more keys than fj_direct_max_keys
// (2^20, fj_direct's bound for its walk of the partitions' slots) held once and dense — j5's 1e7
// rows of id3 — still had its pairs scattered, every partition's table built (16 bytes a slot,
// zero-filled) and each key hashed by the probe: the builds were 43 % of j5's worker samples
// (x86-pc270sp, box-d3). fj_direct_first's own bound is its entry's 24 bits (a row + 1).
// Bars: the partitioned route's bytes (g_fj_direct_first_off) on 1 and 4 workers, keys held once
// made from the key column (counted), a key held twice and the old bound (g_fj_direct_first_big_off)
// not (the partitions built, as before).
fn fjf_big_csvs(dir string, tag string, nk int, dup bool) (string, string) {
	mut xs := []string{cap: 30001}
	xs << 'k,a,v1'
	mut x := u64(270309)
	for i in 0 .. 30000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		xs << '${i64(r % u64(nk + 100)) - 50},${i},${r % 1000}.${r % 100:02}'
	}
	mut ys := []string{cap: nk + 2}
	ys << 'k,e,v2'
	for i in 0 .. nk {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		// i * 7919 mod nk: every key 0 .. nk-1 once, out of row order (nk is not a multiple of 7919)
		ys << '${i64(i) * 7919 % i64(nk)},y${i},${r % 500}.${r % 10}'
	}
	if dup {
		ys << '${nk / 2},ydup,1.5' // one key held twice, by the last row
	}
	px := os.join_path(dir, 'x-${tag}.csv')
	py := os.join_path(dir, 'y-${tag}.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn test_a_direct_join_table_of_more_keys_than_the_slot_walks_bound_is_made_from_the_key_column() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-direct-first-big-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_direct_first_off = false
		g_fj_direct_first_big_off = false
	}
	caps_set_all()
	effects_trace_disable()
	nk := fj_direct_max_keys + 1000
	for dup in [false, true] {
		tag := if dup { 'dup' } else { 'uniq' }
		px, py := fjf_big_csvs(dir, tag, nk, dup)
		prog := fjf_prog(px, py)
		for w in [1, 4] {
			g_fused_workers = w
			g_fj_direct_first_off = true
			g_fj_direct_first_big_off = false
			want := fjf_eval(prog, false)
			assert !want.starts_with('ERR') && !want.contains('CXER'), '${tag} workers ${w}: ${want.limit(300)}'
			g_fj_direct_first_off = false
			for big_off in [false, true] {
				g_fj_direct_first_big_off = big_off
				first0 := g_fj_direct_first
				got := fjf_eval(prog, false)
				assert got == want, '${tag} workers ${w} big_off ${big_off}: answer ${got.limit(200)} differs from the partitions\' ${want.limit(200)}'
				if !dup && !big_off {
					assert g_fj_direct_first > first0, '${tag} workers ${w}: ${nk} keys held once had their partitions built'
				} else {
					assert g_fj_direct_first == first0, '${tag} workers ${w} big_off ${big_off}: a table made from the key column'
				}
			}
		}
	}
}
