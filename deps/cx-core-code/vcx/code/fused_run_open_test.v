module code

import os

// fused_run_open_test.v — cx-core-code#309 (cx pivots TPC-H q21 and q18, cx build --native): the
// run pass (a grouping by an int key in order, fa_scan under FaPlan.runs) opens a group by
// writing its key, first row, count and sums' cells straight into the room the range reserved for
// the chunk (fa_run_reserve), the arrays' lengths set once a chunk. It opened each with seven
// appends — a call and a copy an array — and read every row's key through the column's cell
// reader: at SF1 on box-p (cell box-p-cea22, core f4ba9937, 1 ms samples) q21's two groupings of
// 6 million lines into 1.5 million order keys spent 71 of fa_scan's 145 worker ms in array_push
// and its memmove. The answers stay the walker's bytes on 1, 2, 4 and 5 workers: runs of 1 to 9
// rows, one run of 150,000 rows, negative keys, int and float sums, a count of distinct values,
// a count alone, a [where] after the grouping.

fn fro_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on
fn fro_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,q,v'
	mut x := u64(309036)
	mut key := i64(-900)
	mut left := 4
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

fn fro_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n'
}

fn test_a_run_pass_opens_its_groups_in_the_room_reserved_for_the_chunk() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-open-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
	}
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	h := fro_head(fro_csv(dir))
	progs := {
		// q18's $big: an int and a float sum a key, the groups a [where] keeps
		'sums':  h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.ok] [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], c: \$count}]]]]\n'
		'big':   h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [where [> [\$sum \$group/q] 200]] [yield {k: \$key, sq: [\$sum \$group/q]}]]]]\n'
		// q21's $supps: each key's count of distinct values in a [?to-map], read back
		'map':   h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$present [\$map:get \$m 999999]])]\n'
		'recs':  h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], sq: [\$sum \$group/q], c: \$count}]]]]\n'
		'cnt':   h +
			'  [?to-array [?for [in \$l \$li] [group-by \$l.ok] [yield {k: \$key, c: \$count}]]]]\n'
	}
	for name, prog in progs {
		want := fro_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			runs0 := g_fa_run_groups
			before := g_fa_run_direct
			got := fro_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if g_fa_run_groups > runs0 {
				assert g_fa_run_direct > before, '${name} workers ${w}: the run pass opened its groups by appends'
			}
		}
	}
	// the run pass took the forms at all (else the assertion above read nothing)
	g_fused_workers = 4
	for name in ['sums', 'map'] {
		runs0 := g_fa_run_groups
		fro_eval(progs[name], false)
		assert g_fa_run_groups > runs0, '${name} workers 4: the groups of a key in order were not found as runs'
	}
}
