module code

import os

// fused_run_pages_test.v — cx-core-code#309 (cx pivots TPC-H q21, cx build --native): a run pass
// (a grouping by an int key in order, fa_scan under FaPlan.runs) takes its range's per-group
// arrays — key codes, first rows, counts, the sums' cells — and its rows' group array from ONE
// block of paged scratch a worker (fa_scratch), sized by the range's rows (a range opens at most
// a group a row), carved into the arrays and unmapped when the pass is done. Each array was a
// heap array grown twice a range (fa_run_reserve: the first chunk's rows, then the rate met so
// far) and the row-group array a third: at SF1 on box-p (cell box-p-cea28, core b5fa5153, cx build
// --native, 1 ms samples) q21's fa_scan workers waited on the heap's one lock in 26 of their
// 103 ms there (vgc_alloc_large / array_ensure_cap). The answers stay the walker's bytes on 1, 2,
// 4 and 5 workers, pages on and off: runs of 1 to 9 rows, one run of 150,000 rows, negative
// keys, int and float sums, a count of distinct values, a count alone, a [where] after the
// grouping; no page is left mapped after a pass.

fn frp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows (five chunks): `ok` in order from -900, runs of 1 to 9 rows and one of 150,000
// from row 70,000 on
fn frp_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'ok,sk,q,v'
	mut x := u64(309054)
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

fn frp_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], sk: [cast \$r.sk :int], q: [cast \$r.q :int], v: [cast \$r.v :float]}]]]\n'
}

fn test_a_run_pass_carves_its_arrays_from_one_paged_block_a_range() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-pages-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
		g_fa_scratch_min = 0
		g_fa_run_pages_off = false
	}
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	// a range's block is a few hundred KB here: paged from 16 KB up
	g_fa_scratch_min = 16384
	h := frp_head(frp_csv(dir))
	progs := {
		'sums': h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.ok] [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], c: \$count}]]]]\n'
		'big':  h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [group-by \$l.ok] [where [> [\$sum \$group/q] 200]] [yield {k: \$key, sq: [\$sum \$group/q]}]]]]\n'
		'map':  h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$present [\$map:get \$m 999999]])]\n'
		'recs': h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], sq: [\$sum \$group/q], c: \$count}]]]]\n'
		'cnt':  h +
			'  [?to-array [?for [in \$l \$li] [group-by \$l.ok] [yield {k: \$key, c: \$count}]]]]\n'
	}
	for name, prog in progs {
		want := frp_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_run_pages_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				runs0 := g_fa_run_groups
				before := g_fa_run_paged
				got := frp_eval(prog, false)
				assert got == want, '${name} workers ${w} pages off ${off}: the fused answer differs from the walker\'s'
				fa_scratch_settle()
				assert g_fa_scratch_live == 0, '${name} workers ${w} pages off ${off}: a page was left mapped'
				$if macos {
					if g_fa_run_groups > runs0 && !off {
						assert g_fa_run_paged > before, '${name} workers ${w}: the run pass grew its arrays on the heap'
					}
				}
				if off {
					assert g_fa_run_paged == before, '${name} workers ${w}: pages off, yet a range was paged'
				}
			}
		}
	}
	// the run pass took the forms at all (else the assertions above read nothing)
	g_fa_run_pages_off = false
	g_fused_workers = 4
	for name in ['sums', 'map', 'recs'] {
		runs0 := g_fa_run_groups
		frp_eval(progs[name], false)
		assert g_fa_run_groups > runs0, '${name} workers 4: the groups of a key in order were not found as runs'
	}
}

// cx-core-code#309 piece 82 (run_fresh): a paged block is fresh pages, every byte zero, so a run
// pass that opens a group in it writes the key, the first row and nothing else — the count and
// the sums' cells are the block's zeros. Each group opened wrote zeros to its count and to its
// sum, both extremes and cell count a read column: in q21's query window (cell box-p-cea34,
// cx build --native, box-p arm64) those four stores a group were ~200 of fa_scan's 718 self
// samples ($supps and $lates, ~1.5 million groups each), every store the first write of a page
// no reader touches after (the distinct-counted column's cells are read from the column). The
// answers stay the walker's bytes, the zero stores on and off; g_fa_run_fresh counts the ranges
// that skipped them.
fn test_a_run_pass_on_fresh_pages_writes_no_zero_cells() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-run-fresh-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_run_two_off = false
		g_fa_scratch_min = 0
		g_fa_run_fresh_off = false
	}
	// the range pass and its merge are read here: a grouping of distinct counts alone is written
	// in place with no range block and no merge (piece 94, fused_agg_run_two.v), so that pass is off
	g_fa_run_two_off = true
	caps_set_all()
	effects_trace_disable()
	g_fa_scratch_min = 16384
	h := frp_head(frp_csv(dir))
	progs := {
		'map':  h +
			'      [= \$m [?to-map [?for [in \$l \$li] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]], [\$map:get \$m -900], [\$map:get \$m -899])]\n'
		'late': h +
			'      [= \$m [?to-map [?for [in \$l \$li] [where [> \$l.q 20]] [= \$s \$l.sk] [group-by \$l.ok] [yield (\$key, [\$count [\$distinct \$group/s]])]]]]\n' +
			'  ([\$count [\$map:keys \$m]], [\$sum [\$map:values \$m]])]\n'
		'sums': h +
			'  [?to-array [?for [in \$l \$li] [= \$q \$l.q] [= \$v \$l.v] [group-by \$l.ok] [yield {k: \$key, sq: [\$sum \$group/q], sv: [\$sum \$group/v], mx: [\$max \$group/q], mn: [\$min \$group/q], c: \$count}]]]]\n'
		'recs': h +
			'  [?to-array [?for [in \$l \$li] [= \$s \$l.sk] [= \$q \$l.q] [group-by \$l.ok] [yield {k: \$key, d: [\$count [\$distinct \$group/s]], sq: [\$sum \$group/q], c: \$count}]]]]\n'
		'cnt':  h +
			'  [?to-array [?for [in \$l \$li] [group-by \$l.ok] [yield {k: \$key, c: \$count}]]]]\n'
	}
	for name, prog in progs {
		want := frp_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_run_fresh_off = off
			for w in [1, 2, 4, 5] {
				g_fused_workers = w
				runs0 := g_fa_run_groups
				before := g_fa_run_fresh
				got := frp_eval(prog, false)
				assert got == want, '${name} workers ${w} fresh off ${off}: the fused answer differs from the walker\'s'
				fa_scratch_settle()
				assert g_fa_scratch_live == 0, '${name} workers ${w} fresh off ${off}: a page was left mapped'
				$if macos {
					if g_fa_run_groups > runs0 && !off && name != 'late' {
						assert g_fa_run_fresh > before, '${name} workers ${w}: a run range on fresh pages wrote its zero cells'
					}
				}
				if off {
					assert g_fa_run_fresh == before, '${name} workers ${w}: fresh off, yet a range skipped its zero cells'
				}
			}
		}
	}
}
