module code

import os

// fused_run_two_test.v — cx-core-code#309 piece 94 (run_two; TPC-H q21's $supps and $lates, cx
// build --native): a grouping by an int key in order whose read columns are all counted distinct
// from the column (fa_run_dis_plan) opened its groups a range a worker in the range's own block
// (fa_scan: key, first row, count), copied every range's groups to their merged places
// (fa_run_merge) and then walked the merged groups again for the distinct counts
// (fa_run_dis_range) — three passes over fresh memory for ~1.5 million groups, twice a query: in a
// profile of q21 x20 (cell box-1-cea43, cx build --native, box-1 arm64) fa_run_dis_range 843, the
// merge's copies 746 and fa_scan 544 of the workers' samples. Such a grouping now counts each
// range's groups first (a row opens a group when its key differs from the row before it, the row
// before the range too), so every group's place is known, and then each worker writes its groups'
// keys, first rows, counts and distinct counts straight into the answer's arrays — a group belongs
// to the range its first row is in, and its worker follows it past the range's end
// (g_fa_run_two counts the groupings). A grouping with a laid-out column or an int sum takes the
// range pass and its merge, as before. g_fa_run_two_off (CX_FUSED_RUN_TWO=0): as before.
// Every answer the walker's on 1, 2, 4, 5 and 16 workers, on and off.

fn frt_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on (it covers whole ranges of 4, 5 and 16 workers); `bk` = ok x 4,000,000,007
// (an eight-byte key in the same order); `sk` 0 .. 39 (the long run holds 40 values: more than
// the 16 a group's values are compared pairwise), `n` -20 .. 19, `q` 1 .. 50
fn frt_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,bk,sk,n,q,rd,cd'
	mut x := u64(309094)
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
		sb << '${key},${key * 4000000007},${r[2] % 40},${i64(r[3] % 40) - 20},${r[1] % 50 + 1},${r[0] % 30},${r[3] % 30}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frt_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], bk: [cast \$r.bk :int], sk: [cast \$r.sk :int], n: [cast \$r.n :int], q: [cast \$r.q :int], rd: [cast \$r.rd :int], cd: [cast \$r.cd :int]}]]]\n'
}

fn test_a_run_grouping_of_distinct_counts_writes_its_groups_in_place() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-two-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
	}
	caps_set_all()
	effects_trace_disable()
	h := frt_head(frt_csv(dir))
	// [0] the program; [1] 'two': the groups are written in place, 'merge': the range pass and its merge
	cases := {
		// q21's $supps: each key's distinct count in a [?to-map], read back
		'map':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$map:get \$m -899], [\$present [\$map:get \$m 999999]])]\n',
			'two']
		// q21's $lates: the late lines' distinct suppliers (the grouping reads the kept rows' list)
		'lates': [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.rd \$l.cd]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900])]\n',
			'two']
		// an eight-byte key
		'big':   [
			h +
				'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.bk] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
				'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -3600000006300])]\n',
			'two']
		// two distinct counts and the count, every group a record
		'two':   [
			h +
				'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$d \$l.n] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], b: [\$count [\$distinct \$group/d]], c: \$count}]]]]\n',
			'two']
		// an int sum beside the distinct count: merged, as before
		'recs':  [
			h +
				'  [?to-array [?for [in \$l \$li] [= \$d \$l.n] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/d]], sq: [\$sum \$group/q], c: \$count}]]]]\n',
			'merge']
		// a column read by a distinct count and a max keeps its layout: merged, as before
		'mixed': [
			h +
				'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield {k: \$key, a: [\$count [\$distinct \$group/s]], m: [\$max \$group/s]}]]]]\n',
			'merge']
	}
	for name, c in cases {
		prog := c[0]
		want := frt_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_run_two_off = off
			for w in [1, 2, 4, 5, 16] {
				g_fused_workers = w
				before := g_fa_run_two
				got := frt_eval(prog, false)
				assert got == want, '${name} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				if !off && w > 1 && c[1] == 'two' {
					assert g_fa_run_two > before, '${name} workers ${w}: the groups were merged from the ranges\' blocks'
				}
				if off || c[1] == 'merge' {
					assert g_fa_run_two == before, '${name} workers ${w} off ${off}: the groups were written in place'
				}
			}
		}
	}
}
