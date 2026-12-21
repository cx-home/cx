module code

import os

// fused_join_sums_dict_test.v — cx-core-code#270 (H2O join j4: medium inner on a text factor, id5): a
// join on a TEXT key whose every read is [$count $jn] or a [$sum] over one float field answers from
// the probe when the left side's key column reads one dictionary (design slice 3,
// https://github.com/cx-home/cx-core-code/issues/270#issuecomment-7345603969): each dictionary entry
// is resolved against the build side once, a direct table by the entry's index, and the rest is the
// integer key's path (fj_probe_sums_of). Before it the text key was kept out of that path, and j4
// made its 9 million match pairs and gathered their columns (route counter 0). The answer is the
// gather's byte for byte (g_fj_sum_probe_off) and the walker's.

fn fjsd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: `nx` rows, key 'f<n>' with n in -50 .. 649 (some keys below and above every right key: a few
// hundred distinct values, so the load keeps the column's dictionary); y: one row per key of `ykeys`
fn fjsd_csvs(dir string, tag string, ykeys []i64, nx int) (string, string) {
	mut xs := []string{cap: nx + 1}
	xs << 'k,a,v1'
	mut x := u64(270043)
	for i in 0 .. nx {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		xs << 'f${i64(r % 700) - 50},${i},${r % 1000}.${r % 100:02}'
	}
	mut ys := []string{cap: ykeys.len + 1}
	ys << 'k,e,v2'
	for i, k in ykeys {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << 'f${k},y${i},${r % 500}.${r % 10}'
	}
	px := os.join_path(dir, 'x-${tag}.csv')
	py := os.join_path(dir, 'y-${tag}.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

// j4's shape: the keys yielded as read (text), the floats cast
fn fjsd_prog(px string, py string, rows bool) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: \$r.k, a: [cast \$r.a :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: \$r.k, e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn]' +
		(if rows { ',\n     rows: [?to-array [?for [in \$r \$jn] [where [< \$r.a 300]] [yield (\$r.k, \$r.a, \$r.e)]]]' } else { '' }) + '})]]\n'
}

// want_taken: the probe must sum on the dictionary key (unique right keys); else it may or may not
fn fjsd_check(dir string, name string, ykeys []i64, nx int, walker bool, want_taken bool) {
	px, py := fjsd_csvs(dir, '${name}-${nx}', ykeys, nx)
	for rows in [false, true] {
		prog := fjsd_prog(px, py, rows)
		mut walk := ''
		if walker {
			walk = fjsd_eval(prog, true)
			assert !walk.starts_with('ERR') && !walk.contains('CXER'), '${name}: ${walk.limit(300)}'
		}
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			g_fj_sum_probe_off = true
			gath := fjsd_eval(prog, false)
			g_fj_sum_probe_off = false
			assert !gath.starts_with('ERR') && !gath.contains('CXER'), '${name} workers ${w}: ${gath.limit(300)}'
			if walker {
				assert gath == walk, '${name} workers ${w}: the gather ${gath.limit(200)} differs from the walker ${walk.limit(200)}'
			}
			s0 := g_fj_sum_probe
			d0 := g_fj_sums_dict
			got := fjsd_eval(prog, false)
			assert got == gath, '${name} rows ${rows} workers ${w}: sums in the probe ${got.limit(200)} differ from the gather ${gath.limit(200)}'
			if rows {
				assert g_fj_sum_probe == s0, '${name} workers ${w}: the probe summed a join whose rows are read'
			} else if want_taken {
				assert g_fj_sum_probe > s0 && g_fj_sums_dict > d0, '${name} workers ${w}: a join on a dictionary key made the matches its readers only count and sum (route counter ${g_fj_sum_probe - s0}, dictionary ${g_fj_sums_dict - d0})'
			}
		}
	}
}

fn test_a_join_on_a_dictionary_key_read_only_by_count_and_float_sums_sums_in_the_probe() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-sums-dict-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_sum_probe_off = false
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
		dup << i64(k % 200) - 20
	}
	// 30,000 left rows: the walker's answer too; 150,000: matches over blocks of 65,536 and more
	// than one chunk, held to the gather's answer
	fjsd_check(dir, 'uniq', uniq, 30000, true, true)
	fjsd_check(dir, 'uniq', uniq, 150000, false, true)
	// a right key held by two rows: not a direct table, the gather answers
	fjsd_check(dir, 'dup', dup, 30000, true, false)
}
