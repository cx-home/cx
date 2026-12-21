module code

import os

// fused_map_fill_test.v — cx-core-code#309 (cx pivots TPC-H q21, cx build --native): a [?to-map] of
// a grouping by an int key in order (the run pass), its groups in their own order, has its keys
// ascending and distinct, so its direct table (one cell a key value in [min, max]) takes its
// least and greatest key from the two ends and is filled on the workers, a range of keys a worker
// — each range's cells apart from every other's (fa_dir_fill). The table was scanned for its
// bounds and filled on the caller's thread: at SF1 on box-p (cell box-p-cea28, core b5fa5153,
// 1 ms samples) 6 + 2 ms of q21's 53.6 for $supps and $lates (1.5 million keys each), the first
// writes of a 48 MB table. The answers are the walker's bytes on 1, 2, 4 and 5 workers with the
// fill on and off (CX_FUSED_MAP_FILL_PAR=0, g_fa_map_fill_off): about 150,000 keys with gaps of
// 1 to 3, negative keys, keys read back present and absent, a [where] after the grouping (the
// groups not in their own order: the caller's fill).

fn fmf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -5000, runs of 1 to 3 rows
fn fmf_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk'
	mut x := u64(309053)
	mut key := i64(-5000)
	mut left := 2
	for _ in 0 .. 300000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		if left == 0 {
			key += i64(r % 3) + 1
			left = int((r >> 4) % 3) + 1
		}
		left--
		sb << '${key},${(r >> 8) % 40}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn test_a_run_grouping_map_fills_its_direct_table_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-fill-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_map_fill_off = false
	}
	caps_set_all()
	effects_trace_disable()
	p := fmf_csv(dir)
	h := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int]}]]]\n'
	// every key from -5000 on read back: present ones and the gaps
	back := '  [?to-array [?for [in \$k [\$range -5005 [+ -5000 450000]]] [= \$v [\$map:get \$m \$k]] [where [\$present \$v]] [yield [+ [* \$k 100] \$v]]]]]\n'
	progs := {
		'count':    h +
			'      [= \$m [?to-map [?for [in \$l \$li] [group-by \$l.ok] [yield (\$key, \$count)]]]]\n' + back
		'distinct': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' + back
		'sum':      h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$sum \$group/s])]]]]\n' + back
		'where':    h +
			'      [= \$m [?to-map [?for [in \$l \$li] [group-by \$l.ok] [where [> \$count 1]] [yield (\$key, \$count)]]]]\n' + back
	}
	for name, prog in progs {
		want := fmf_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_map_fill_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				got := fmf_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
			}
		}
	}
	g_fa_map_fill_off = false
	g_fused_workers = 4
	// the run pass's maps: a fold of each group ('count' folds nothing — the dense pass groups it,
	// its groups in their first rows' order, which need not hold their keys ascending: the
	// caller's fill)
	for name in ['distinct', 'sum'] {
		before := g_fa_map_fill_par
		runs := g_fa_run_groups
		fmf_eval(progs[name], false)
		assert g_fa_map_fill_par > before, '${name} workers 4: the direct table was filled on the caller (run passes +${g_fa_run_groups - runs})'
	}
	g_fa_map_fill_off = true
	off0 := g_fa_map_fill_par
	fmf_eval(progs['distinct'], false)
	assert g_fa_map_fill_par == off0, 'distinct workers 4 off: CX_FUSED_MAP_FILL_PAR=0 filled on the workers'
}
