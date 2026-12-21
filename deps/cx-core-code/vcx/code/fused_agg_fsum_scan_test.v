module code

import os

// fused_agg_fsum_scan_test.v — https://github.com/cx-home/cx-core-code/issues/339 S5 (H2O g5 at one
// core, 2.35x DuckDB): sum v1, v2, v3 by id6 — 100,000 groups — on one worker lays the float
// column v3 out per group (fa_place), then folds each group's cells (fa_fold): 12.2 % of the
// query's samples (box-p p339a/g5.sample.txt). With one part the scan finds each row's group in row
// order, so it adds the row's cell there: a [$sum] into the group's FBlockSums (RULING SUM-270 (a)'s
// blocks of 65,536 of the group's cells, sum_blocks.v), a [$math:mean] into its left fold from 0.0
// — no layout, no placing, no fold. The answers are the walker's, byte for byte, on 1 and 3 workers,
// over floats with -0.0, +inf, -inf, NaN (a group holding both infinities) and a group of more
// than 65,536 rows (two of SUM-270's blocks).

const ffs_rows = 300000

// ffs_csv: k a key of 100,000 values plus key 0 on every fourth row (75,000 rows: two blocks), kf
// its value mod 7 (few groups), v1 an int, v a float with -0.0 on every 13th row, and m its
// multiplier — 10.0 on the rows that overflow to an infinity: +inf twice into key 7 and -inf once
// into it (NaN), +inf into key 8, -inf into key 9
fn ffs_csv() string {
	mut sb := []string{cap: ffs_rows + 1}
	sb << 'k,kf,v1,v,m'
	mut x := u64(339005)
	for i in 0 .. ffs_rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		mut k := if i % 4 == 0 { u64(0) } else { r % 100000 + 1 }
		mut v := '${f64(r % 1000000000) / 1000.0 - 500000.0:.3f}'
		mut m := '1.0'
		if i % 13 == 0 {
			v = '-0.0'
		}
		if i in [1001, 50001, 120001] {
			k = 7
			v = if i == 50001 { '-1e308' } else { '1e308' }
			m = '10.0'
		} else if i == 2001 {
			k = 8
			v = '1e308'
			m = '10.0'
		} else if i == 3001 {
			k = 9
			v = '-1e308'
			m = '10.0'
		}
		sb << '${k},${k % 7},${r % 5 + 1},${v},${m}'
	}
	return sb.join('\n') + '\n'
}

fn ffs_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {k: [cast \$r.k :int], kf: [cast \$r.kf :int], v1: [cast \$r.v1 :int], v: [* [cast \$r.v :float] [cast \$r.m :float]]}]]]\n  [?to-array ${q}]]"
}

fn ffs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	mark := g_io_reg.next_id
	defer {
		g_fused_force_off = false
		for id in mark + 1 .. g_io_reg.next_id + 1 {
			io_close_id(id)
		}
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

struct FfsCase {
	name  string
	query string
	lay   bool // on one worker today: the float column is laid out per group (fa_place)
}

const ffs_cases = [
	FfsCase{'g5', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v \$r.v] [group-by \$r.k] [yield {k: \$key, v1: [\$sum \$group/v1], v: [\$sum \$group/v]}]]', true},
	FfsCase{'mean', '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.k] [yield {k: \$key, m: [\$math:mean \$group/v]}]]', true},
	FfsCase{'sum and mean', '[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.k] [yield {k: \$key, s: [\$sum \$group/v], m: [\$math:mean \$group/v]}]]', true},
	FfsCase{'few groups', '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v \$r.v] [group-by \$r.kf] [yield {kf: \$key, v1: [\$math:mean \$group/v1], s: [\$sum \$group/v], m: [\$math:mean \$group/v]}]]', false},
]

// the g5 shape on one worker: the float column is summed in the scan, so the range pass lays no
// column out (g_fa_lay_unfilled: 1 -> 0); the answers are the walker's on 1 and 3 workers
fn test_one_part_sums_a_float_column_in_its_scan_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-fsum-scan-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'f.csv')
	os.write_file(path, ffs_csv()) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for c in ffs_cases {
		prog := ffs_program(path, c.query)
		g_fused_workers = 0
		walk := ffs_eval(prog, true)
		assert !walk.starts_with('ERR '), '${c.name}: ${walk.limit(200)}'
		assert walk.contains('nan') && walk.contains('+inf.0') && walk.contains('-inf.0'), '${c.name}: the infinities and NaN are not in the answer'
		for workers in [1, 3] {
			g_fused_workers = workers
			before_agg := g_fused_agg_runs
			before_lay := g_fa_lay_unfilled
			fused := ffs_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${c.name} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${c.name} on ${workers} workers: the kernels\' answer differs from the walker\'s'
			if workers == 1 {
				assert g_fa_lay_unfilled == before_lay, '${c.name} on one worker: the range pass laid the float column out (g_fa_lay_unfilled +${g_fa_lay_unfilled - before_lay})'
			}
		}
		// the scan's sums on one worker only (g_fa_scan_fsums), and the switch off (CX_FA_FSUM=0's
		// g_fa_fsum_off) answers the layout's fold: the same bytes
		g_fused_workers = 1
		before_fs := g_fa_scan_fsums
		on := ffs_eval(prog, false)
		assert g_fa_scan_fsums == before_fs + 1, '${c.name}: the scan did not sum the float column'
		g_fused_workers = 3
		before_fs3 := g_fa_scan_fsums
		_ := ffs_eval(prog, false)
		assert g_fa_scan_fsums == before_fs3, '${c.name} on 3 workers: a scan summed (one part only)'
		g_fused_workers = 1
		g_fa_fsum_off = true
		before_off := g_fa_scan_fsums
		before_lay_off := g_fa_lay_unfilled
		off := ffs_eval(prog, false)
		g_fa_fsum_off = false
		assert g_fa_scan_fsums == before_off, '${c.name}: the switch off still summed in the scan'
		if c.lay {
			assert g_fa_lay_unfilled == before_lay_off + 1, '${c.name}: the switch off did not lay the column out'
		}
		assert off == on, '${c.name}: the scan\'s sums differ from the layout\'s fold'
	}
}

// a float column another fold reads as a whole (a deviation) stays laid out: the scan sums no
// column, and the answer is the walker's
fn test_a_float_column_a_deviation_reads_is_still_laid_out() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-fsum-dev-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	path := os.join_path(dir, 'f.csv')
	os.write_file(path, ffs_csv()) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := ffs_program(path,
		'[?for [in \$r \$d] [= \$v \$r.v] [group-by \$r.k] [yield {k: \$key, s: [\$sum \$group/v], sd: [\$math:stddev \$group/v]}]]')
	g_fused_workers = 0
	walk := ffs_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	g_fused_workers = 1
	before_fs := g_fa_scan_fsums
	fused := ffs_eval(prog, false)
	assert g_fa_scan_fsums == before_fs, 'a column a deviation reads was summed in the scan'
	assert fused == walk, "the kernels' answer differs from the walker's"
}
