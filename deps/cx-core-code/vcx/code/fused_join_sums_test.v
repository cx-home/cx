module code

import os

// fused_join_sums_test.v — cx-core-code#270 (H2O join j1 / j2): a join bound by a [?let] whose every
// read is [$count $jn] or a [$sum] over one float field of it ([?for [in $r $jn] [yield $r.F]], or
// [$map:get $r "F"] under [where [!= $w null]]) answers those reads from the probe — the count and
// each field's sum over the matches, the floats added in the fixed blocks of 65,536 by their place
// among the join's matches (RULING SUM-270 (a), sum_blocks.v) — and makes no match pairs and no
// gathered columns: fj_probe and the gather held ~9 of j1's 9.5 ms (box-p) / 48 of 57 (box-d3,
// box-p-pc270ph / x86-pc270ph, perf-core270/fj-phases). The answer is the gather's bit for bit
// (g_fj_sum_probe_off) and the walker's; a reader of anything else (here the rows) keeps the gather.

fn fjss_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: `nx` rows, k in -50 .. 649 (some keys below and above every right key); y: the rows `ys`
fn fjss_csvs(dir string, tag string, ykeys []i64, nx int) (string, string) {
	mut xs := []string{cap: nx + 1}
	xs << 'k,a,v1'
	mut x := u64(270031)
	for i in 0 .. nx {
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

fn fjss_prog(px string, py string, rows bool) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn]' +
		(if rows { ',\n     rows: [?to-array [?for [in \$r \$jn] [where [< \$r.a 300]] [yield (\$r.k, \$r.a, \$r.e)]]]' } else { '' }) + '})]]\n'
}

// want_taken: the probe must sum (unique dense keys, the H2O j1 / j2 shape); else it may or may not
fn fjss_check(dir string, name string, ykeys []i64, nx int, walker bool, want_taken bool) {
	px, py := fjss_csvs(dir, '${name}-${nx}', ykeys, nx)
	for rows in [false, true] {
		prog := fjss_prog(px, py, rows)
		mut walk := ''
		if walker {
			walk = fjss_eval(prog, true)
			assert !walk.starts_with('ERR') && !walk.contains('CXER'), '${name}: ${walk.limit(300)}'
		}
		for w in [1, 3, 4, 8] {
			g_fused_workers = w
			g_fj_sum_probe_off = true
			gath := fjss_eval(prog, false)
			g_fj_sum_probe_off = false
			assert !gath.starts_with('ERR') && !gath.contains('CXER'), '${name} workers ${w}: ${gath.limit(300)}'
			if walker {
				assert gath == walk, '${name} workers ${w}: the gather ${gath.limit(200)} differs from the walker ${walk.limit(200)}'
			}
			s0 := g_fj_sum_probe
			got := fjss_eval(prog, false)
			assert got == gath, '${name} rows ${rows} workers ${w}: sums in the probe ${got.limit(200)} differ from the gather ${gath.limit(200)}'
			if rows {
				assert g_fj_sum_probe == s0, '${name} workers ${w}: the probe summed a join whose rows are read'
			} else if want_taken {
				assert g_fj_sum_probe > s0, '${name} workers ${w}: the gather made columns its readers only sum'
			}
		}
	}
}

fn test_a_join_read_only_by_count_and_float_sums_sums_in_the_probe() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-sums-${os.getpid()}')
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
	mut sparse := []i64{}
	for k in 0 .. 300 {
		sparse << i64(k) * 100003 + 7
	}
	sparse << 12
	sparse << 40
	// 30,000 left rows: the walker's answer too; 300,000: matches over four blocks of 65,536,
	// held to the gather's answer (the walker's nested loop takes minutes there)
	fjss_check(dir, 'uniq', uniq, 30000, true, true)
	fjss_check(dir, 'uniq', uniq, 300000, false, true)
	fjss_check(dir, 'dup', dup, 30000, true, false)
	fjss_check(dir, 'dup', dup, 300000, false, false)
	fjss_check(dir, 'sparse', sparse, 30000, true, false)
}
