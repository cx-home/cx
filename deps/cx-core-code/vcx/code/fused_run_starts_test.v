module code

import os

// fused_run_starts_test.v — cx-core-code#309 (cx pivots TPC-H q21 and q18, cx build --native): a
// grouping by an int key in order (the run pass, fa_range_groups under FaPlan.runs) that lays a
// column out by group — q21's [$count [$distinct $group/s]] over 1.5 million order keys — reads
// each range's first slots straight from the groups' offsets: a range's local group is the merged
// group at its place (fa_run_merge), and only a range's first group can hold rows of the ranges
// before it. The caller's thread copied the groups' offsets whole (6 MB) and walked every range's
// groups through the copy to find them, and walked every group once more for the int sums of a
// grouping that sums no int: at SF1 on box-p (cell box-p-cea21, core 232877be, 1 ms samples)
// fa_range_groups held q21's caller 17 serial ms of the query's 90 (9 in the copies).
// The answers stay the walker's bytes on 1, 2, 4 and 5 workers: runs of 1 to 9 rows, one run of
// 150,000 rows across three chunk boundaries (a range that is one group, the group of the ranges
// on both sides), a count of distinct values, int and float sums, a count alone.

fn frs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order, runs of 1 to 9 rows and one of 150,000 from row
// 70,000 on
fn frs_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,q,v'
	mut x := u64(309033)
	mut key := i64(-500)
	mut left := 2
	for i in 0 .. 300000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = if i >= 70000 && i < 70010 { 150000 } else { int(r[1] % 9) + 1 }
		}
		left--
		sb << '${key},${r[2] % 40},${r[3] % 50 + 1},${r[1] % 1000}.${r[2] % 100:02}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frs_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n'
}

fn test_a_run_passes_ranges_read_their_first_slots_from_the_groups_offsets() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-starts-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_run_dis_off = false
		g_fused_workers = 0
	}
	// the layout's run starts are read here: a distinct count no other output reads is counted from
	// the column's rows with no layout (fused_agg_run_distinct.v), so that kernel is off
	g_fa_run_dis_off = true
	caps_set_all()
	effects_trace_disable()
	h := frs_head(frs_csv(dir))
	// [0] the program, [1] 'lay': the grouping lays a column out by group
	progs := {
		// q21's $supps: each key's count of distinct values in a [?to-map], read back
		'map':  [
			h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -500], [\$present [\$map:get \$m 999999]])]\n',
			'lay',
		]
		// the same as records, every group's answer in the bytes
		'recs': [
			h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], c: \$count}]]]]\n',
			'lay',
		]
		// q18's $big: an int and a float sum a key
		'sums': [
			h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.ok] [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], c: \$count}]]]]\n',
			'',
		]
		// both: a laid-out column beside an int sum
		'both': [
			h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], sq: [\$sum \$group/q]}]]]]\n',
			'lay',
		]
		'cnt':  [
			h +
			'  [?to-array [?for [in \$l \$li] [group-by \$l.ok] [yield {k: \$key, c: \$count}]]]]\n',
			'',
		]
	}
	for name, q in progs {
		want := frs_eval(q[0], true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			runs0 := g_fa_run_groups
			before := g_fa_run_starts
			got := frs_eval(q[0], false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if q[1] == 'lay' && w > 1 && g_fa_run_groups > runs0 {
				assert g_fa_run_starts > before, '${name} workers ${w}: the ranges\' first slots were found through a copy of the offsets'
			}
		}
	}
	// the run pass took q21's form at all (else the assertion above read nothing)
	g_fused_workers = 4
	runs0 := g_fa_run_groups
	frs_eval(progs['map'][0], false)
	assert g_fa_run_groups > runs0, 'map workers 4: the groups of a key in order were not found as runs'
}
