module code

import os

// fused_int_runs_test.v — cx-core-code#309 (cx pivots H2O g1q5, cx build --native): a grouping by one
// int key of many groups (a first chunk that opens more than fa_part_min_groups) whose values span a
// code (fa_pack_plan's range read, one part) takes the packed key's run route — its rows listed by
// hash partition with the code and the read cells (fa_intern_runs), each partition folded in one walk
// over its run (fa_irun_fold). It took the row-list partitions (fa_part_groups' rows, fa_part_fold),
// each partition's rows read back from the whole list's columns: H2O g1q5 (sum v1 v2 v3 by id6, 1e5
// groups in 1e7 rows) on box-p (cell box-p-cea30, stack-r12z19, cx build --native, W/symh30) spent
// fa_part_fold 147 + FaTable_find 93 + fa_part_at / FaStep_at 50 of the workers' samples there. The
// answers are the walker's bytes on 1, 2, 4 and 5 workers (300,000 rows, five chunks): g1q5's shape
// (int and float sums), a mean, a max and a min, a [$count] beside a [$max], negative keys, a column with null
// cells, a [where] before the group-by, a near-unique key (fanned), and a key whose values span past
// 2^62 (no code: the row lists, as before); the same with CX_FUSED_INT_RUNS=0 (g_fa_int_runs_off).
// Piece 76 (unfilled): the listing's per-chunk slot and code buffers (fa_irun_list) are written
// before they are read, so they come unfilled (g_fa_irun_unfilled) — the same answers.

fn fir_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows: `k` one of 30,011 keys from -15,000, `u` near-unique in no order, `z` a key of 9,001
// values spread over [-2^62, 2^62], `a` 1 .. 100, `b` a float with hundredths, `c` an int or empty (a
// null cell one row in seven)
fn fir_csv(dir string) string {
	mut sb := []string{cap: 300001}
	sb << 'k,u,z,a,b,c'
	mut x := u64(309069)
	for i in 0 .. 300000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 23
		}
		k := i64(r[0] % 30011) - 15000
		zv := (i64(r[1] % 9001) - 4500) * i64(1024819115206086)
		c := if r[2] % 7 == 0 { '' } else { '${r[2] % 1000}' }
		sb << '${k},${(i64(i) * 7919) % 300007},${zv},${r[2] % 100 + 1},${r[1] % 1000}.${r[2] % 100:02},${c}'
	}
	p := os.join_path(dir, 'g.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fir_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$d [?for [in \$r \$r0] [yield {k: [cast \$r.k :int], u: [cast \$r.u :int], z: [cast \$r.z :int], a: [cast \$r.a :int], b: [cast \$r.b :float], c: [?if [= \$r.c ""] [then null] [else [cast \$r.c :int]]]}]]]\n'
}

fn test_a_grouping_by_one_int_key_of_many_groups_takes_the_run_route() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-int-runs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_int_runs_off = false
		g_fa_drun_off = false
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	// the run route itself: a key of codes few enough for an array would fold by its code
	// (fused_agg_drun.v), or in waves (fused_agg_wave.v), each its own test
	g_fa_drun_off = true
	g_fa_wave_off = true
	caps_set_all()
	effects_trace_disable()
	h := fir_head(fir_csv(dir))
	progs := {
		// g1q5's shape: int and float sums by one int key of ~30,000 groups
		'g1q5':   h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sa: [\$sum \$group/a], sb: [\$sum \$group/b]}]]]]\n'
		'mean':   h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, ma: [\$avg \$group/a], xb: [\$max \$group/b], na: [\$min \$group/a]}]]]]\n'
		'count':  h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.k] [yield {k: \$key, n: \$count, xa: [\$max \$group/a]}]]]]\n'
		'nulls':  h +
			'  [?to-array [?for [in \$r \$d] [= \$c \$r.c] [group-by \$r.k] [yield {k: \$key, sc: [\$sum \$group/c], n: \$count}]]]]\n'
		'where':  h +
			'  [?to-array [?for [in \$r \$d] [where [> \$r.a 30]] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sb: [\$sum \$group/b]}]]]]\n'
		'unique': h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.u] [yield {u: \$key, sa: [\$sum \$group/a], n: \$count}]]]]\n'
	}
	// the forms that must take the route (a [where] or a null read may leave it for another pass)
	mut took := 0
	for name, prog in progs {
		want := fir_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_int_runs
			ub := g_fa_irun_unfilled
			got := fir_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if w > 1 && name in ['g1q5', 'mean', 'count', 'unique'] {
				assert g_fa_int_runs > before, '${name} workers ${w}: the one int key was not listed in runs'
				assert g_fa_irun_unfilled > ub, '${name} workers ${w}: the run listing zero-filled its chunk buffers'
				took++
			}
		}
	}
	assert took > 0
	// a key whose values span past 2^62: no code, the row lists — the same answer
	wide := h +
		'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.z] [yield {z: \$key, sa: [\$sum \$group/a]}]]]]\n'
	wwant := fir_eval(wide, true)
	assert !wwant.starts_with('ERR'), 'wide: ${wwant.limit(200)}'
	g_fused_workers = 4
	wb := g_fa_int_runs
	assert fir_eval(wide, false) == wwant, 'wide: the fused answer differs from the walker\'s'
	assert g_fa_int_runs == wb, 'wide: a key past a code was listed in runs'
	// CX_FUSED_INT_RUNS=0: the row lists, the same answers
	g_fa_int_runs_off = true
	for name, prog in progs {
		want := fir_eval(prog, true)
		before := g_fa_int_runs
		got := fir_eval(prog, false)
		assert got == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_int_runs == before, '${name} off: listed in runs with the switch off'
	}
}

// Piece 81 (scatter_cols): a partition's groups are written to their ranks an output at a time —
// the first rows, the counts, the int sums, then each output's cells through raw pointers — not a
// group at a time over every output (H2O g1q10's ~10 million groups: fa_part_scatter 3,786 of the
// query samples in its query window, cell box-p-cea34, cx build --native, box-p arm64). The answers
// are the walker's bytes on 2, 4 and 5 workers with the switch on and off (g_fa_scatter_cols_off),
// the scatter counted (g_fa_scatter_cols) on, and not off; a top-N output keeps the group loop.
fn test_a_partitions_groups_are_scattered_an_output_at_a_time() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-scatter-cols-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_scatter_cols_off = false
		g_fa_drun_off = false
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	// the run route's partitions (fused_agg_drun.v's code ranges scatter the same way, its own test)
	g_fa_drun_off = true
	g_fa_wave_off = true
	caps_set_all()
	effects_trace_disable()
	h := fir_head(fir_csv(dir))
	progs := [
		h + '  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sa: [\$sum \$group/a], sb: [\$sum \$group/b]}]]]]\n',
		h + '  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, ma: [\$avg \$group/a], xb: [\$max \$group/b], na: [\$min \$group/a]}]]]]\n',
		h + '  [?to-array [?for [in \$r \$d] [= \$c \$r.c] [group-by \$r.k] [yield {k: \$key, sc: [\$sum \$group/c], n: \$count}]]]]\n',
		h + '  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [group-by \$r.u] [yield {u: \$key, sa: [\$sum \$group/a], n: \$count}]]]]\n',
		h + '  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by (\$r.u, \$r.k)] [yield {u: [\$nth \$key 1], k: [\$nth \$key 2], sb: [\$sum \$group/b], n: \$count}]]]]\n',
	]
	mut on_hits := u64(0)
	for pi, prog in progs {
		want := fir_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${pi}: ${want.limit(200)}'
		for off in [false, true] {
			g_fa_scatter_cols_off = off
			for w in [2, 4, 5] {
				g_fused_workers = w
				s0 := g_fa_scatter_cols
				got := fir_eval(prog, false)
				assert got == want, '${pi} workers ${w} off ${off}: the fused answer differs from the walker\'s'
				if off {
					assert g_fa_scatter_cols == s0, '${pi} workers ${w}: scattered an output at a time with the switch off'
				} else {
					on_hits += g_fa_scatter_cols - s0
				}
			}
		}
	}
	assert on_hits > 0, 'no partition was scattered an output at a time'
}
