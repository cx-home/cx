module code

import os

// fused_agg_drun_test.v — https://github.com/cx-home/cx-core-code/issues/270 (cx pivots H2O g1q5, cx build --native):
// a packed key of many groups whose codes fit an array folds by the code (fused_agg_drun.v) — each
// worker counts its rows, keeps their first rows and sums their int columns by code, the float
// columns listed by code range and folded in row order — instead of listing every row with its
// entry, hash, code and cells by hash partition (fa_intern_runs, fa_irun_fold). H2O g1q5 (sum v1 v2
// v3 by id6) on box-d3 x86 (x86-pc270gp2): fa_irun_list 771 + fa_irun_fold 559 of the workers'
// samples. The answers are the walker's bytes on 1, 2, 4 and 5 workers (300,000 rows, five chunks):
// g1q5's shape (int and float sums), means of an int and a float column, a [$count] beside sums,
// negative keys, and a group of more than 65,536 rows (RULING SUM-270 (a)'s blocks); the route
// counted (g_fa_drun_runs) on more than one worker; a tuple key packed into one code answers the
// walker's bytes by whichever pass takes it. Left for the run route, the same answers: a [$max] (not a sum or mean), a column with null cells, an int cell past
// ±fa_drun_abs (g_fa_drun_bails), and every form with the switch off (g_fa_drun_off).

fn fdr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows of `cols` (k, j, a, b, c, z): `k` one of 30,011 keys from -15,000 (with `big`: half
// the first 140,000 rows key 7, one group past a block), `j` 0 .. 9, `a` 1 .. 100, `b` a float with
// hundredths, `c` an int or empty (a null cell one row in seven), `z` an int of up to 2^40 — a
// file of its own columns each, since a list made of every column takes another pass
fn fdr_csv(dir string, name string, cols []string, big bool) string {
	mut sb := []string{cap: 300001}
	sb << cols.join(',')
	mut x := u64(270309)
	for i in 0 .. 300000 {
		mut r := []u64{len: 3}
		for q in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[q] = x >> 23
		}
		k := if big && i < 140000 && r[0] % 2 == 0 { i64(7) } else { i64(r[0] % 30011) - 15000 }
		mut row := []string{}
		for c in cols {
			row << match c {
				'k' {
					'${k}'
				}
				'j' {
					'${r[1] % 10}'
				}
				'a' {
					'${r[2] % 100 + 1}'
				}
				'b' {
					'${r[1] % 1000}.${r[2] % 100:02}'
				}
				'c' {
					if r[2] % 7 == 0 { '' } else { '${r[2] % 1000}' }
				}
				's' {
					// a text key of 8,009 values, 12 bytes each (H2O's id3 shape): few enough new
					// values in a first piece that the column keeps its dictionary
					'id${r[0] % 8009:010}'
				}
				else {
					'${r[0] % (u64(1) << 40)}'
				}
			}
		}
		sb << row.join(',')
	}
	p := os.join_path(dir, name)
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fdr_head(p string, cols []string) string {
	mut ys := []string{}
	for c in cols {
		ys << match c {
			'b' { 'b: [cast \$r.b :float]' }
			'c' { 'c: [?if [= \$r.c ""] [then null] [else [cast \$r.c :int]]]' }
			's' { 's: \$r.s' }
			else { '${c}: [cast \$r.${c} :int]' }
		}
	}
	return
		"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$d [?for [in \$r \$r0] [yield {${ys.join(', ')}}]]]\n'
}

fn test_a_packed_key_of_codes_few_enough_for_an_array_folds_by_the_code() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-drun-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_drun_off = false
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	// the fold in waves (fused_agg_wave.v) takes these shapes first: off, so the fold by code answers
	g_fa_wave_off = true
	caps_set_all()
	effects_trace_disable()
	gc := ['k', 'j', 'a', 'b']
	h := fdr_head(fdr_csv(dir, 'g.csv', gc, true), gc)
	nc := ['k', 'c']
	hn := fdr_head(fdr_csv(dir, 'n.csv', nc, false), nc)
	wc := ['k', 'b', 'z']
	hw := fdr_head(fdr_csv(dir, 'w.csv', wc, false), wc)
	took := {
		// g1q5's shape: int and float sums by one int key of ~30,000 groups
		'g1q5':  h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sa: [\$sum \$group/a], sb: [\$sum \$group/b]}]]]]\n'
		'mean':  h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, ma: [\$math:mean \$group/a], mb: [\$math:mean \$group/b]}]]]]\n'
		'count': h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, n: \$count, sa: [\$sum \$group/a], mb: [\$math:mean \$group/b], sb: [\$sum \$group/b]}]]]]\n'
		// g1q8's shape: the largest two of a float column, over the range's layout
		'top':   h +
			'  [?to-array [?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, top: [?for-array [in \$v \$group/b] [order-by \$v desc] [take 2] [yield \$v]]}]]]]\n'
	}
	left := {
		'max':   h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sa: [\$sum \$group/a], xb: [\$max \$group/b]}]]]]\n'
		'nulls': hn +
			'  [?to-array [?for [in \$r \$d] [= \$c \$r.c] [group-by \$r.k] [yield {k: \$key, sc: [\$sum \$group/c], n: \$count}]]]]\n'
	}
	mut hits := 0
	for name, prog in took {
		want := fdr_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_drun_runs
			got := fdr_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if w > 1 {
				assert g_fa_drun_runs > before, '${name} workers ${w}: the key was not folded by its code'
				hits++
			}
		}
		// the switch off: the run route, the same answer, not counted
		g_fa_drun_off = true
		g_fused_workers = 4
		before := g_fa_drun_runs
		assert fdr_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_drun_runs == before, '${name} off: folded by its code with the switch off'
		g_fa_drun_off = false
	}
	assert hits == 12
	// a tuple key packed into one code: the walker's bytes, by whichever pass takes it
	tuple := h +
		'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by (\$r.k, \$r.j)] [yield {k: [\$nth \$key 1], j: [\$nth \$key 2], sa: [\$sum \$group/a], sb: [\$sum \$group/b], n: \$count}]]]]\n'
	twant := fdr_eval(tuple, true)
	assert !twant.starts_with('ERR') && !twant.contains('CXER'), 'tuple: ${twant.limit(200)}'
	for w in [1, 2, 4, 5] {
		g_fused_workers = w
		assert fdr_eval(tuple, false) == twant, 'tuple workers ${w}: the fused answer differs from the walker\'s'
	}
	for name, prog in left {
		want := fdr_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [2, 4] {
			g_fused_workers = w
			before := g_fa_drun_runs
			assert fdr_eval(prog, false) == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			assert g_fa_drun_runs == before, '${name} workers ${w}: folded by its code'
		}
	}
	// an int cell past ±fa_drun_abs: the workers' walk bails, the run route answers
	wide := hw +
		'  [?to-array [?for [in \$r \$d] [= \$z \$r.z] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sz: [\$sum \$group/z], sb: [\$sum \$group/b]}]]]]\n'
	wwant := fdr_eval(wide, true)
	assert !wwant.starts_with('ERR'), 'wide: ${wwant.limit(200)}'
	g_fused_workers = 4
	wb := g_fa_drun_bails
	wr := g_fa_drun_runs
	assert fdr_eval(wide, false) == wwant, "wide: the fused answer differs from the walker's"
	assert g_fa_drun_bails > wb, 'wide: an int cell past the bound did not bail'
	assert g_fa_drun_runs == wr, 'wide: folded by its code past the bound'
}

// https://github.com/cx-home/cx-core-code/issues/270 (design slice 2, H2O g1q3 / g1q7 by id3): one dictionary text key
// of many groups takes its dictionary index as its code (no plan pass; the span the dictionary's
// length) and folds by the code — g3's shape (an int sum and a float mean) and g7's (an int
// column's [$max] less another's [$min], order-free in the walk) — the walker's bytes on 1, 2, 4
// and 5 workers, counted (g_fa_drun_runs) on more than one; the switch off, the same bytes.
fn test_a_dictionary_key_of_many_groups_folds_by_its_index() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-drun-dict-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_drun_off = false
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	dc := ['s', 'j', 'a', 'b']
	h := fdr_head(fdr_csv(dir, 'd.csv', dc, false), dc)
	took := {
		// g1q3's shape: sum v1, mean v3 by id3
		'g3':  h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.s] [yield {s: \$key, sa: [\$sum \$group/a], mb: [\$math:mean \$group/b]}]]]]\n'
		// g1q7's shape: max v1 - min v2 by id3
		'g7':  h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$j \$r.j] [group-by \$r.s] [yield {s: \$key, r: [- [\$max \$group/a] [\$min \$group/j]]}]]]]\n'
		// both, with a count and an int column summed beside its max
		'mix': h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$j \$r.j] [= \$b \$r.b] [group-by \$r.s] [yield {s: \$key, n: \$count, sa: [\$sum \$group/a], xa: [\$max \$group/a], na: [\$min \$group/a], ma: [\$math:mean \$group/a], sb: [\$sum \$group/b], r: [- [\$max \$group/a] [\$min \$group/j]]}]]]]\n'
	}
	mut hits := 0
	for name, prog in took {
		want := fdr_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_drun_runs
			wbefore := g_fa_wave_runs
			got := fdr_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if w > 1 {
				if name == 'g3' {
					// slice 4b: the fold in waves (fused_agg_wave.v) takes g3's shape (an int sum, a
					// float mean) before the fold by code — fa_wave_shape refuses g7's and mix's
					// [$max] / [$min] / arith, which the fold by code keeps
					assert g_fa_wave_runs > wbefore, '${name} workers ${w}: the dictionary key was not folded by its code in waves'
					assert g_fa_drun_runs == before, '${name} workers ${w}: folded by its code with the waves on'
				} else {
					assert g_fa_drun_runs > before, '${name} workers ${w}: the dictionary key was not folded by its code'
				}
				hits++
			}
		}
		g_fa_drun_off = true
		g_fused_workers = 4
		before := g_fa_drun_runs
		assert fdr_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_drun_runs == before, '${name} off: folded by its code with the switch off'
		g_fa_drun_off = false
	}
	assert hits == 9
}


// fused_agg_drun_top_test.v — https://github.com/cx-home/cx-core-code/issues/270 G8-A (H2O g1q8, the largest two
// v3 by id6; 1e7 rows, 1e5 groups): the fold by code (fused_agg_drun.v) listed every row's code and
// float cell by code range (12 bytes a row) and laid each range out by group again (8 bytes a row)
// only to keep each group's first N in an order — about 200 MB of the statement's collected heap at
// 1e7 rows, so a collection landed inside g8's statement (box-p-dc270p1: 57.67 ms, 48.6 with no
// collection in it). A top-N of floats is the same in any row order (equal floats are the same
// value; a NaN or a signed zero bails), so each worker keeps a code's N best of its rows in its walk
// (C heap) and the fold merges the workers' kept values: no row listed, no layout.
//   answers: the walker's bytes on 1, 2, 4 and 5 workers for a top 2 desc, a top 3 asc, two tops of
//            one column (desc 2, asc 1) beside an int sum and a count, and a top beside a sum of the SAME column
//            (that column stays listed: not walk-folded); the switch off (g_fa_drun_top_off), the same;
//   counted: g_fa_drun_tops grows by the walk-folded tops only;
//   heap:    the g1q8 statement allocates fewer collected-heap bytes than with the switch off by at
//            least 16 bytes a row (the listing's 12 and the layout's 8, less slack).

fn fdt_bytes(prog string) i64 {
	out := fdr_eval(prog, false)
	i := out.index('B') or { return -1 }
	return out[i + 1..].all_before('"').all_before(' ').trim_space().i64()
}

fn test_a_top_n_of_floats_folds_in_the_workers_walk_by_code() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-drun-top-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_drun_top_off = false
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	g_fa_wave_off = true
	caps_set_all()
	effects_trace_disable()
	gc := ['k', 'j', 'a', 'b']
	h := fdr_head(fdr_csv(dir, 'g.csv', gc, true), gc)
	// [walk-folded tops, program]
	progs := {
		'top2':   1
		'top3':   1
		'two':    2
		'shared': 0
	}
	src := {
		'top2':   h +
			'  [?to-array [?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, top: [?for-array [in \$v \$group/b] [order-by \$v desc] [take 2] [yield \$v]]}]]]]\n'
		'top3':   h +
			'  [?to-array [?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, low: [?for-array [in \$v \$group/b] [order-by \$v] [take 3] [yield \$v]]}]]]]\n'
		'two':    h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, n: \$count, sa: [\$sum \$group/a], tb: [?for-array [in \$v \$group/b] [order-by \$v desc] [take 2] [yield \$v]], tl: [?for-array [in \$v \$group/b] [order-by \$v] [take 1] [yield \$v]]}]]]]\n'
		'shared': h +
			'  [?to-array [?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sb: [\$sum \$group/b], top: [?for-array [in \$v \$group/b] [order-by \$v desc] [take 2] [yield \$v]]}]]]]\n'
	}
	for name, folded in progs {
		prog := src[name]
		want := fdr_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_drun_tops
			runs := g_fa_drun_runs
			got := fdr_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if w > 1 {
				assert g_fa_drun_runs > runs, '${name} workers ${w}: the key was not folded by its code'
				assert g_fa_drun_tops - before == u64(folded), '${name} workers ${w}: ${g_fa_drun_tops - before} tops folded in the walk, want ${folded}'
			}
		}
		g_fa_drun_top_off = true
		g_fused_workers = 4
		before := g_fa_drun_tops
		assert fdr_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_drun_tops == before, '${name} off: folded in the walk with the switch off'
		g_fa_drun_top_off = false
	}
	// the heap: g1q8's statement between two snapshots, the load collected before it
	hb := "[?lib 'cx-stdlib/prof' as=prof]\n" + h +
		'      [= \$g0 [\$prof:gc-trigger]]\n      [= \$s0 [\$prof:mem-snapshot]]\n' +
		'      [= \$ans [?to-array [?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, top: [?for-array [in \$v \$group/b] [order-by \$v desc] [take 2] [yield \$v]]}]]]]\n' +
		'      [= \$s1 [\$prof:mem-snapshot]]\n' +
		'  [?str "B{[- \$s1@gc-bytes-allocated-total \$s0@gc-bytes-allocated-total]} N{[\$count \$ans]}"]]\n'
	g_fused_workers = 4
	on := fdt_bytes(hb)
	g_fa_drun_top_off = true
	off := fdt_bytes(hb)
	g_fa_drun_top_off = false
	println('fused_agg_drun_top: g1q8 shape, 300,000 rows, statement heap bytes on ${on} off ${off}')
	assert on > 0 && off > 0, 'heap: no byte count (on ${on}, off ${off})'
	assert off - on >= i64(16) * 300000, 'heap: the statement allocated ${on} collected-heap bytes, off ${off}: the walk fold saves under 16 bytes a row'
}
