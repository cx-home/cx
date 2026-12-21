module code

import os

// fused_agg_top_scan_test.v — https://github.com/cx-home/cx-core-code/issues/339 piece P6
// fa-top-scan (LEVERS T1, H2O g8 at one core): a chunk-range group-by on ONE worker whose read
// column is read only by top-N outputs ([?for-array [in $v $group/X] [order-by $v desc] [take N]
// [yield $v]]) keeps each group's first N in the order as the scan visits its rows — the fold's own
// stable insertion into the kept run, per row in row order — so the column is not laid out
// (no row-to-group array, no fa_place) and the fold does not walk it. A NaN or a signed zero leaves
// the comprehension to the grouped pass, as the fold's insertion does. The answers are the
// walker's, byte for byte; on more than one worker, with a column another aggregate also reads,
// or with the switch off (CX_FA_TOPSCAN=0 / g_fa_topscan_off) the layout answers as before.
// g_fa_topscan_runs counts the groupings it answered.

fn fts_csv(rows int, ids int, negzero bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id6,k2,v1,v3'
	mut x := u64(339339)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for k in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		mut v3 := '${f64(r[2] % 10000000) / 100000.0:.6f}'
		if i % 7 == 3 {
			// ties within a group: the same value twice
			v3 = '${f64(r[0] % 50):.1f}'
		}
		if negzero && i == rows / 2 {
			v3 = '-0.0'
		}
		sb << '${r[0] % u64(ids) + 1},${r[0] % 2},${r[1] % 5 + 1},${v3}'
	}
	return sb.join('\n') + '\n'
}

fn fts_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id6: [cast \$r.id6 :int], k2: [cast \$r.k2 :int], v1: [cast \$r.v1 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
}

fn fts_eval(prog string, walker bool) string {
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

const fts_scan_cases = [
	// H2O g1q8's shape: the largest two of a float by an int key of many groups
	'[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, largest2_v3: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]]}]]',
	// an int column's least three
	'[?for [in \$r \$d] [= \$v1 \$r.v1] [group-by \$r.id6] [yield {id6: \$key, least3_v1: [?for-array [in \$v \$group/v1] [order-by \$v] [take 3] [yield \$v]]}]]',
	// two top-Ns of the one column, a count, by a key of two groups (groups past N rows each)
	'[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.k2] [yield {k2: \$key, n: \$count, hi: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 4] [yield \$v]], lo: [?for-array [in \$v \$group/v3] [order-by \$v asc] [take 1] [yield \$v]]}]]',
	// a top-N column beside a laid-out one (a mean of another float column keeps its layout)
	'[?for [in \$r \$d] [= \$v3 \$r.v3] [= \$v1 \$r.v1] [group-by \$r.id6] [yield {id6: \$key, top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]], m: [\$math:stddev \$group/v1]}]]',
	// take 0
	'[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.k2] [yield {k2: \$key, none: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 0] [yield \$v]]}]]',
]

// a column another aggregate also reads stays laid out, as does a top-N past fa_topscan_take_max
const fts_lay_cases = [
	'[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.k2] [yield {k2: \$key, top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 65] [yield \$v]]}]]',
	'[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id6] [yield {id6: \$key, top: [?for-array [in \$v \$group/v3] [order-by \$v desc] [take 2] [yield \$v]], s: [\$math:stddev \$group/v3]}]]',
]

fn test_a_top_n_read_alone_on_one_worker_keeps_its_run_in_the_scan_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-top-scan-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_topscan_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// many groups (an int key of 40,000 values over 200,000 rows: the direct slot map), and a
	// key of a span past the direct map's (by hash)
	for ids in [40000, 3000000] {
		path := os.join_path(dir, 'g${ids}.csv')
		os.write_file(path, fts_csv(200000, ids, false)) or { panic(err) }
		for q in fts_scan_cases {
			prog := fts_program(path, q)
			g_fused_workers = 0
			walk := fts_eval(prog, true)
			assert !walk.starts_with('ERR '), walk.limit(200)
			// one worker: the scan keeps the runs
			g_fused_workers = 1
			g_fa_topscan_off = false
			before_agg := g_fused_agg_runs
			before := g_fa_topscan_runs
			fused := fts_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${q.limit(60)} (ids ${ids}): the aggregate kernels did not answer'
			assert fused == walk, '${q.limit(60)} (ids ${ids}): the scan\'s top-N differs from the walker\'s'
			assert g_fa_topscan_runs == before + 1, '${q.limit(60)} (ids ${ids}): the top-N was not kept in the scan'
			// the switch off: the layout and the fold, as before
			g_fa_topscan_off = true
			before_off := g_fa_topscan_runs
			off := fts_eval(prog, false)
			assert off == walk, '${q.limit(60)} (ids ${ids}): the switch off differs from the walker'
			assert g_fa_topscan_runs == before_off, '${q.limit(60)} (ids ${ids}): the switch did not turn the scan\'s top-N off'
			g_fa_topscan_off = false
			// more than one worker: the layout (piece T1 is the one-part pass)
			for workers in [3, 7] {
				g_fused_workers = workers
				before_w := g_fa_topscan_runs
				many := fts_eval(prog, false)
				assert many == walk, '${q.limit(60)} (ids ${ids}) on ${workers} workers: differs from the walker'
				assert g_fa_topscan_runs == before_w, '${q.limit(60)} (ids ${ids}) on ${workers} workers: the scan kept the top-N on more than one part'
			}
		}
		for q in fts_lay_cases {
			prog := fts_program(path, q)
			g_fused_workers = 0
			walk := fts_eval(prog, true)
			assert !walk.starts_with('ERR '), walk.limit(200)
			g_fused_workers = 1
			before := g_fa_topscan_runs
			fused := fts_eval(prog, false)
			assert fused == walk, '${q.limit(60)} (ids ${ids}): differs from the walker'
			assert g_fa_topscan_runs == before, '${q.limit(60)} (ids ${ids}): a column another aggregate reads was not laid out'
		}
	}
}

fn test_a_signed_zero_leaves_the_scans_top_n_to_the_grouped_pass() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-top-scan-z-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	path := os.join_path(dir, 'z.csv')
	os.write_file(path, fts_csv(50000, 4000, true)) or { panic(err) }
	prog := fts_program(path, fts_scan_cases[0])
	g_fused_workers = 0
	walk := fts_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	g_fused_workers = 1
	before := g_fa_topscan_runs
	fused := fts_eval(prog, false)
	assert fused == walk, 'a signed zero: the answer differs from the walker\'s'
	assert g_fa_topscan_runs == before, 'a signed zero: the scan answered a top-N the walker\'s sort orders'
}
