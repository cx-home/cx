module code

import os

// fused_agg_wave_test.v — https://github.com/cx-home/cx-core-code/issues/270 (design-core270a's design, section 3 (2), slice
// 4): a key whose codes fit an array, few groups or many, folds by the code in waves (fused_agg_wave.v)
// — step P: a worker claims a chunk, folds its order-free outputs (count, first row, int sums) by code
// into its own arrays and writes the order-dependent cells (a float column's) into the chunk's slot of
// a reused ring, by owner range; step F: a worker claims an owner range and folds its cells from the
// wave's slots in chunk order — so the column is read once, with no list of every row and no segment
// lays. H2O g1q4's shape (means of v1 v2 v3 by id4: an int key of 100 groups, the segment route
// before) and g1q5's (sums of v1 v2 v3 by id6: an int key of many groups, the fold by code's list
// before), a [$count] beside sums and means, and a group past 65,536 rows (RULING SUM-270 (a)'s
// blocks; a mean's left fold over more than one wave): the walker's bytes on 1, 2, 4 and 5 workers
// (300,000 rows, five chunks), the route counted (g_fa_wave_runs) on more than one worker; with the
// switch off (g_fa_wave_off) the same bytes, not counted. Left to today's routes, the same bytes: a
// column with null cells, a float's first N in an order (a top-N).
//
// Slice 4b (design comment 7352182973): step P only codes and partitions — every cell (the code, its
// row, the int cells at their stored width, the float cells) goes through the ring to its owner
// range, which folds count, first row, int sums and floats in its own arrays and opens its groups
// in first-row order: no worker's by-code arrays (g_fa_wave_wcode), no sort in step G
// (g_fa_wave_gsort). g1q3's shape (a 12-byte text key of 8,009 values) folds in waves too; a key of
// few groups (g1q4's shape) keeps the segment route (g_fa_wave_few: none).

fn fwv_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows of `cols`: `k` one of 30,011 keys from -15,000, `q` one of 100 keys from 1 — with
// `big`, half of rows 20,000 .. 160,000 key 7 (a group past a 65,536-cell block; off the first 256 KB piece, so a key of many groups reads many there) — `j` 0 .. 9, `a`
// 1 .. 100, `b` a float with hundredths, `c` an int or empty (a null cell one row in seven)
fn fwv_csv(dir string, name string, cols []string, big bool) string {
	mut sb := []string{cap: 300001}
	sb << cols.join(',')
	mut x := u64(270404)
	for i in 0 .. 300000 {
		mut r := []u64{len: 3}
		for q in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[q] = x >> 23
		}
		seven := big && i >= 20000 && i < 160000 && r[0] % 2 == 0
		k := if seven { i64(7) } else { i64(r[0] % 30011) - 15000 }
		q := if seven { i64(7) } else { i64(r[0] % 100) + 1 }
		mut row := []string{}
		for c in cols {
			row << match c {
				'k' {
					'${k}'
				}
				'q' {
					'${q}'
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
				's' {
					'id${r[0] % 8009:010}'
				}
				't' {
					'id${(r[0] / 100) % 100:03}'
				}
				'i' {
					'${(r[1] >> 10) % 1000}'
				}
				'e' {
					'${(r[2] >> 8) % 1000}.${r[1] % 100:02}'
				}
				else {
					if r[2] % 7 == 0 { '' } else { '${r[2] % 1000}' }
				}
			}
		}
		sb << row.join(',')
	}
	p := os.join_path(dir, name)
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fwv_head(p string, cols []string) string {
	mut ys := []string{}
	for c in cols {
		ys << match c {
			'b' { 'b: [cast \$r.b :float]' }
			'e' { 'e: [cast \$r.e :float]' }
			's' { 's: \$r.s' }
			't' { 't: \$r.t' }
			'c' { 'c: [?if [= \$r.c ""] [then null] [else [cast \$r.c :int]]]' }
			else { '${c}: [cast \$r.${c} :int]' }
		}
	}
	return
		"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$d [?for [in \$r \$r0] [yield {${ys.join(', ')}}]]]\n'
}

fn test_a_key_whose_codes_fit_an_array_folds_by_the_code_in_waves() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-wave-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	gc := ['k', 'q', 'j', 'a', 'b', 's']
	h := fwv_head(fwv_csv(dir, 'g.csv', gc, true), gc)
	nc := ['q', 'c', 'b']
	hn := fwv_head(fwv_csv(dir, 'n.csv', nc, false), nc)
	took := {
		// g1q5's shape: sums of two int columns and a float column by an int key of ~30,000 groups
		'g5':      h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$j \$r.j] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, sa: [\$sum \$group/a], sj: [\$sum \$group/j], sb: [\$sum \$group/b]}]]]]\n'
		// g1q3's shape: sum v1, mean v3 by a 12-byte text key of 8,009 values (id3)
		'g3':      h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.s] [yield {s: \$key, sa: [\$sum \$group/a], mb: [\$math:mean \$group/b]}]]]]\n'
		// a float column summed and averaged beside a count and an int mean, many groups
		'manymix': h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, n: \$count, sb: [\$sum \$group/b], mb: [\$math:mean \$group/b], ma: [\$math:mean \$group/a]}]]]]\n'
	}
	// slice 4b: a key of few groups keeps the segment route (g1q4's shape; design slice 4a) — the
	// waves' few-group branch is gone
	few := {
		// g1q4's shape: means of two int columns and a float column by an int key of 100 groups
		'g4':     h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$j \$r.j] [= \$b \$r.b] [group-by \$r.q] [yield {q: \$key, ma: [\$math:mean \$group/a], mj: [\$math:mean \$group/j], mb: [\$math:mean \$group/b]}]]]]\n'
		'fewmix': h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by \$r.q] [yield {q: \$key, n: \$count, sb: [\$sum \$group/b], mb: [\$math:mean \$group/b], sa: [\$sum \$group/a]}]]]]\n'
	}
	left := {
		'nulls': hn +
			'  [?to-array [?for [in \$r \$d] [= \$c \$r.c] [= \$b \$r.b] [group-by \$r.q] [yield {q: \$key, sc: [\$sum \$group/c], mb: [\$math:mean \$group/b]}]]]]\n'
		'top':   h +
			'  [?to-array [?for [in \$r \$d] [= \$b \$r.b] [group-by \$r.k] [yield {k: \$key, top: [?for-array [in \$v \$group/b] [order-by \$v desc] [take 2] [yield \$v]]}]]]]\n'
	}
	mut hits := 0
	wcode0 := g_fa_wave_wcode
	gsort0 := g_fa_wave_gsort
	few0 := g_fa_wave_few
	for name, prog in took {
		want := fwv_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_wave_runs
			got := fwv_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if w > 1 {
				assert g_fa_wave_runs > before, '${name} workers ${w}: the key was not folded by its code in waves'
				hits++
			}
		}
		// the switch off: today's routes, the same answer, not counted
		g_fa_wave_off = true
		g_fused_workers = 4
		before := g_fa_wave_runs
		assert fwv_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_wave_runs == before, '${name} off: folded in waves with the switch off'
		g_fa_wave_off = false
	}
	assert hits == 9
	// slice 4b: no worker's by-code arrays, no sort in step G — every cell through the ring to its
	// owner range, whose groups open in first-row order
	assert g_fa_wave_wcode == wcode0, 'a worker made by-code arrays (${g_fa_wave_wcode - wcode0})'
	assert g_fa_wave_gsort == gsort0, 'step G sorted a range\'s groups (${g_fa_wave_gsort - gsort0})'
	for name, prog in few {
		want := fwv_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			assert fwv_eval(prog, false) == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
		}
	}
	assert g_fa_wave_few == few0, 'a key of few groups folded in waves (${g_fa_wave_few - few0})'
	for name, prog in left {
		want := fwv_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [2, 4] {
			g_fused_workers = w
			before := g_fa_wave_runs
			assert fwv_eval(prog, false) == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			assert g_fa_wave_runs == before, '${name} workers ${w}: folded in waves'
		}
	}
}

// Slice 5 (design-core270f, DESIGN comment 7367285110 section 4; state/design270/P5-brief.txt): a
// [$math:correlation] folds in waves — pass 1 the means (the exact int sums by code in the workers'
// own arrays when both columns are int and the codes are at most 65,536, else a pass of the ring:
// a float column's mean is its left fold), pass 2 the co-moments in row order through the ring.
// H2O g1q9's shape (a two-part key of a 100-value text part and a 100-value int part, 10,000
// groups; [* $c $c] of the correlation of two int columns), an int and a float column's, two float
// columns': the walker's bytes on 1, 2, 4 and 5 workers, counted (g_fa_wave_corr, and for the ints
// g_fa_wave_own1) on more than one worker. A correlation over a column with null cells stays with
// today's routes.
fn test_a_correlation_folds_in_waves() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-wave-corr-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	gc := ['t', 'q', 'a', 'i', 'b', 'e', 'c']
	h := fwv_head(fwv_csv(dir, 'g9.csv', gc, false), gc)
	took := {
		// g1q9's shape: r2 of two int columns by (id2, id4)
		'g9':   h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$i \$r.i] [group-by (\$r.t, \$r.q)] [yield [?let [= \$c [\$math:correlation \$group/a \$group/i]] {t: [\$nth \$key 1], q: [\$nth \$key 2], r2: [* \$c \$c]}]]]]]\n'
		// an int and a float column, beside a count and a float mean
		'g9f':  h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], n: \$count, mb: [\$math:mean \$group/b], c: [\$math:correlation \$group/a \$group/b]}]]]]\n'
		// two float columns
		'g9ff': h +
			'  [?to-array [?for [in \$r \$d] [= \$e \$r.e] [= \$b \$r.b] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], c: [\$math:correlation \$group/e \$group/b]}]]]]\n'
	}
	mut hits := 0
	own0 := g_fa_wave_own1
	for name, prog in took {
		want := fwv_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		for w in [1, 2, 4, 5] {
			g_fused_workers = w
			before := g_fa_wave_corr
			got := fwv_eval(prog, false)
			assert got == want, '${name} workers ${w}: the fused answer differs from the walker\'s'
			if w > 1 {
				assert g_fa_wave_corr > before, '${name} workers ${w}: the correlation was not folded in waves'
				hits++
			}
		}
		g_fa_wave_off = true
		g_fused_workers = 4
		before := g_fa_wave_corr
		assert fwv_eval(prog, false) == want, '${name} off: the fused answer differs from the walker\'s'
		assert g_fa_wave_corr == before, '${name} off: folded in waves with the switch off'
		g_fa_wave_off = false
	}
	assert hits == 9
	// g9's ints: pass 1 in the workers' own by-code arrays (3 worker counts)
	assert g_fa_wave_own1 >= own0 + 3, 'pass 1 of the ints did not run in the workers\' arrays (${g_fa_wave_own1 - own0})'
	// a column with null cells: today's routes
	nulls := h +
		'  [?to-array [?for [in \$r \$d] [= \$c \$r.c] [= \$a \$r.a] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], c: [\$math:correlation \$group/c \$group/a]}]]]]\n'
	want := fwv_eval(nulls, true)
	assert !want.starts_with('ERR'), 'nulls: ${want.limit(200)}'
	for w in [2, 4] {
		g_fused_workers = w
		before := g_fa_wave_corr
		assert fwv_eval(nulls, false) == want, 'nulls workers ${w}: the fused answer differs from the walker\'s'
		assert g_fa_wave_corr == before, 'nulls workers ${w}: folded in waves'
	}
}

// https://github.com/cx-home/cx-core-code/issues/270 slice 5 (pc270-p5b, 12-03): a load's first chunk is
// its first piece (fused_load_first_piece, 256 KB): on rows of H2O G1's width (about 50 bytes) it
// holds about 5,000 rows, where g1q9's 10,000 (id2, id4) groups open only about 3,900 — under
// fa_part_min_groups, so `many` read the grouping as few and g1q9 took the segment route
// (fa_scan + fa_place), never the waves. A correlation's grouping that folds in waves judges its
// groups over the first fa_wave_est_rows rows: here ten columns of about 50 bytes a row, the first
// chunk 4,874 rows with 3,875 of the (t, q) pairs — the waves, the walker's bytes.
fn test_a_correlation_over_wide_rows_folds_in_waves() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-wave-corr-wide-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	gc := ['t', 'q', 'a', 'i', 's', 'b', 'e', 'k', 'c', 'j']
	h := fwv_head(fwv_csv(dir, 'g9w.csv', gc, false), gc)
	prog := h +
		'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$i \$r.i] [group-by (\$r.t, \$r.q)] [yield [?let [= \$c [\$math:correlation \$group/a \$group/i]] {t: [\$nth \$key 1], q: [\$nth \$key 2], r2: [* \$c \$c]}]]]]]\n'
	want := fwv_eval(prog, true)
	assert !want.starts_with('ERR') && !want.contains('CXER'), 'g9w: ${want.limit(200)}'
	for w in [2, 4, 5] {
		g_fused_workers = w
		before := g_fa_wave_corr
		got := fwv_eval(prog, false)
		assert got == want, 'g9w workers ${w}: the fused answer differs from the walker\'s'
		assert g_fa_wave_corr > before, 'g9w workers ${w}: a first chunk of few groups kept the correlation out of the waves'
	}
}
