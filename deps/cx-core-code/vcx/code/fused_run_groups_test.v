module code

import os

// fused_run_groups_test.v — cx-core-code#309 (the column engine for cx pivots): a grouping by one
// int key that arrives in non-decreasing order finds its groups as the key's runs. TPC-H's
// lineitem is written an order at a time, so [group-by $l.l_orderkey] (q18's $big, q21's $supps
// and $lates: 6 million rows into 1.5 million groups) meets each key's rows side by side — yet
// the aggregate kernels hashed every row to find its group and merged the workers' groups through
// one more hash table on the caller's thread (q18: 73 of the caller's 122 query ms in that merge,
// cell box-p-cea8, cx build --native, box-p arm64), or partitioned the rows by the key's hash
// first. A key in order needs neither: a row opens a group when its key differs from the row
// before it, and a worker's groups follow the last worker's.
//
// The answers stay the walker's bytes on 1 and 4 workers: runs of every length across chunk and
// worker boundaries, one long run, negative keys, int and float sums, a count of distinct
// values, a [?to-map]; and a key out of order — one late row, or a descending key — is grouped as
// before (no run pass).
//
// Piece 72 (merge_par): with g_fa_run_merge_par_all (a test's: every run merge on the workers,
// whatever its groups) the same answers on 1 and 4 workers — an empty range (three chunks on four
// workers), a run across chunks — and the merge counted as the workers' (g_fa_run_merge_par).
//
// Piece 76 (unfilled): a range's per-chunk key and row-group buffers (fa_scan) and the workers'
// merged first rows, counts and keys (fa_run_merge) are written before they are read, so they come
// unfilled (no zero fill: q21's query window spent ~5 ms a query in __bzero under those
// allocations, cell box-p-cea34, cx build --native, box-p) — the same answers, the buffers counted
// as unfilled (g_fa_scan_unfilled, g_fa_merge_unfilled).

fn frg_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 150,000 rows: `ok` in order (runs of 1 to 9 rows, one run of 20,000 from row 60,000 on), `bad`
// the same with one row out of order near the end, `dn` descending
fn frg_csv(dir string) string {
	mut sb := []string{cap: 150001}
	sb << 'ok,bad,dn,sk,q,v'
	mut x := u64(309015)
	mut key := i64(-2000)
	mut left := 3 // the first key, -2000, holds three rows
	for i in 0 .. 150000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		if left == 0 {
			key += i64(r[0] % 3) + 1
			left = if i >= 60000 && i < 60010 { 20000 } else { int(r[1] % 9) + 1 }
		}
		left--
		bad := if i == 140001 { key - 500 } else { key }
		sb << '${key},${bad},${-key},${r[2] % 40},${r[3] % 50 + 1},${r[1] % 1000}.${r[2] % 100:02}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn frg_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], bad: [cast \$r.bad :int], dn: [cast \$r.dn :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n'
}

// q18's shape: a sum per key, the groups kept by it
fn frg_sums(h string, key string) string {
	return h + '  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v]\n' +
		'      [group-by \$l.${key}]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], c: \$count}]]]]\n'
}

// q21's shape: a [?to-map] of each key's count of distinct values, read back
fn frg_map(h string, key string) string {
	return h +
		'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.${key}] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
		'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -2000], [\$present [\$map:get \$m 999999]])]\n'
}

// a [where] before the grouping: the kept rows' keys are in order too
fn frg_where(h string, key string) string {
	return h + '  [?to-array [?for [in \$l \$li] [where [> \$l.q 20]] [= \$q \$l.q]\n' +
		'      [group-by \$l.${key}] [where [> [\$sum \$group/q] 150]]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], c: \$count}]]]]\n'
}

fn test_a_grouping_by_an_int_key_in_order_finds_its_groups_as_runs() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-groups-${os.getpid()}')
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
	h := frg_head(frg_csv(dir))
	progs := [frg_sums(h, 'ok'), frg_map(h, 'ok'), frg_where(h, 'ok'), frg_sums(h, 'bad'),
		frg_map(h, 'bad'), frg_sums(h, 'dn'), frg_map(h, 'dn')]
	names := ['sums', 'map', 'where', 'sums-late-row', 'map-late-row', 'sums-descending',
		'map-descending']
	// whether the program's ungated grouping is by a key in order (the [where] case's grouping is
	// over its kept rows: answered as before, its answers the walker's)
	runs := [true, true, false, false, false, false, false]
	defer {
		g_fa_run_merge_par_all = false
	}
	for all in [false, true] {
	g_fa_run_merge_par_all = all
	for pi, prog in progs {
		want := frg_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			g_fa_run_groups = 0
			g_fa_run_merge_par = 0
			g_fa_scan_unfilled = 0
			g_fa_merge_unfilled = 0
			got := frg_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			if runs[pi] && w > 1 {
				assert g_fa_run_groups > 0, '${names[pi]} workers ${w}: the groups of a key in order were not found as runs'
			}
			if pi >= 3 {
				assert g_fa_run_groups == 0, '${names[pi]} workers ${w}: a key out of order was grouped as runs'
			}
			if all && runs[pi] && w > 1 {
				assert g_fa_run_merge_par > 0, '${names[pi]} workers ${w}: the run merge stayed on the caller'
				assert g_fa_merge_unfilled > 0, '${names[pi]} workers ${w}: the merged arrays were zero-filled'
			}
			if runs[pi] {
				assert g_fa_scan_unfilled > 0, '${names[pi]} workers ${w}: the chunk buffers of a range were zero-filled'
			}
		}
	}
	}
}
