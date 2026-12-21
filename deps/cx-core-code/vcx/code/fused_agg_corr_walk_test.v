module code

import os

// fused_agg_corr_walk_test.v — https://github.com/cx-home/cx-core-code/issues/339 piece P8 (K1,
// design-core339b's LEVERS comment 7411703409): at one worker a grouping whose laid-out columns
// are read only by [$math:correlation] lays out no column — pass 1 walks the part's rows adding
// each group's two sums in row order (the fold's sx / sy), pass 2 walks them again adding the
// co-moments per group in row order with the means sx / n, sy / n: the fold's two passes in the
// same order, so the same bits, with no fa_place and no layout (H2O g1q9 at one core: fa_place
// 39.3 % + fa_fold 26.7 % of the samples). The walker's bytes for g1q9's shape (two int columns by
// a two-part key, [* $c $c]), a float and an int column, two float columns, two correlations beside
// a count, and a one-int key of ~30,000 groups of ~10 rows (groups of one row answer NaN); counted
// (g_fa_corr_walk) at one worker only; with the switch off (g_fa_corr_walk_off, CX_FA_CORRWALK=0)
// the same bytes, not counted; on 4 workers the same bytes, not counted. A correlation column a
// mean also reads keeps the layout (not counted, the same bytes).

// the helpers of fused_agg_wave_test.v (fwv_*), copied: a test file is compiled alone
fn fcw_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// 300,000 rows of `cols`: `k` one of 30,011 keys from -15,000, `q` one of 100 keys from 1 — with
// `big`, half of rows 20,000 .. 160,000 key 7 (a group past a 65,536-cell block; off the first 256 KB piece, so a key of many groups reads many there) — `j` 0 .. 9, `a`
// 1 .. 100, `b` a float with hundredths, `c` an int or empty (a null cell one row in seven)
fn fcw_csv(dir string, name string, cols []string, big bool) string {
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

fn fcw_head(p string, cols []string) string {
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

fn test_a_correlation_at_one_worker_walks_the_rows_twice_with_no_layout() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-corr-walk-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fa_corr_walk_off = false
		g_fa_wave_off = false
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	gc := ['t', 'q', 'k', 'a', 'i', 'b', 'e']
	h := fcw_head(fcw_csv(dir, 'g9.csv', gc, true), gc)
	took := {
		// g1q9's shape: r2 of two int columns by (id2, id4)
		'g9':    h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$i \$r.i] [group-by (\$r.t, \$r.q)] [yield [?let [= \$c [\$math:correlation \$group/a \$group/i]] {t: [\$nth \$key 1], q: [\$nth \$key 2], r2: [* \$c \$c]}]]]]]\n'
		// a float and an int column
		'g9fi':  h +
			'  [?to-array [?for [in \$r \$d] [= \$b \$r.b] [= \$a \$r.a] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], c: [\$math:correlation \$group/b \$group/a]}]]]]\n'
		// two float columns
		'g9ff':  h +
			'  [?to-array [?for [in \$r \$d] [= \$e \$r.e] [= \$b \$r.b] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], c: [\$math:correlation \$group/e \$group/b]}]]]]\n'
		// two correlations sharing a column, beside a count
		'g9two': h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$i \$r.i] [= \$e \$r.e] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], n: \$count, c1: [\$math:correlation \$group/a \$group/i], c2: [\$math:correlation \$group/e \$group/a]}]]]]\n'
		// one int key of ~30,000 small groups
		'k':     h +
			'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$e \$r.e] [group-by \$r.k] [yield {k: \$key, c: [\$math:correlation \$group/a \$group/e]}]]]]\n'
	}
	for name, prog in took {
		want := fcw_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(200)}'
		g_fused_workers = 1
		g_fa_corr_walk_off = false
		before := g_fa_corr_walk
		got := fcw_eval(prog, false)
		assert got == want, '${name} at one worker: the fused answer differs from the walker\'s'
		assert g_fa_corr_walk > before, '${name} at one worker: the correlation did not walk the rows'
		// the switch off: the layout and the fold, the same bytes
		g_fa_corr_walk_off = true
		before_off := g_fa_corr_walk
		assert fcw_eval(prog, false) == want, '${name} switch off: the answer differs'
		assert g_fa_corr_walk == before_off, '${name} switch off: the walk was taken'
		g_fa_corr_walk_off = false
		// more than one worker: today's routes
		g_fused_workers = 4
		before_4 := g_fa_corr_walk
		assert fcw_eval(prog, false) == want, '${name} on 4 workers: the answer differs'
		assert g_fa_corr_walk == before_4, '${name} on 4 workers: the walk was taken'
	}
	// a correlation column a mean also reads: the layout, not the walk
	mixed := h +
		'  [?to-array [?for [in \$r \$d] [= \$a \$r.a] [= \$b \$r.b] [group-by (\$r.t, \$r.q)] [yield {t: [\$nth \$key 1], q: [\$nth \$key 2], n: \$count, mb: [\$math:mean \$group/b], c: [\$math:correlation \$group/a \$group/b]}]]]]\n'
	want_m := fcw_eval(mixed, true)
	g_fused_workers = 1
	before_m := g_fa_corr_walk
	assert fcw_eval(mixed, false) == want_m, 'mixed at one worker: the answer differs'
	assert g_fa_corr_walk == before_m, 'mixed at one worker: the walk was taken over a column a mean reads'
}
