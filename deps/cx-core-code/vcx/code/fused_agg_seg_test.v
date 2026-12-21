module code

import os

// fused_agg_seg_test.v — https://github.com/cx-home/cx-core-code/issues/270 (H2O g4 at all cores): a chunk-range
// group-by whose laid-out columns are floats with no null cell, read only by [$math:mean] and
// [$sum], takes the segment route (fa_seg_ok): the scan writes each row's float cells into its
// local group's segments (one array a local group and column, in row order) and the fold walks a
// group's segments range by range — the group's cells in row order, as the layout held them, with
// no placing pass and no row-to-group array over the range. The answers are the walker's, byte for
// byte, on 1, 3 and 7 workers: H2O q4's three means by a 100-group int key, a float [$sum] and mean by
// a 2-group key (each group's 100,000 cells cross the 65,536-cell blocks of RULING SUM-270 (a)), two
// float columns. A [$math:stddev] reader keeps the layout; g_fa_seg_off turns the route off.

fn fs_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id4,k2,v1,v2,v3'
	mut x := u64(270270)
	for _ in 0 .. rows {
		mut r := []u64{len: 4}
		for k in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		sb << '${r[0] % 100 + 1},${r[0] % 2},${r[1] % 5 + 1},${r[2] % 15 + 1},${f64(r[3] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

fn fs_program(path string, q string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$x [\$csv:rows [\$io:open '${path}' \"r\"]]]\n      [= \$d [?for [in \$r \$x] [yield {id4: [cast \$r.id4 :int], k2: [cast \$r.k2 :int], v1: [cast \$r.v1 :int], v2: [cast \$r.v2 :int], v3: [cast \$r.v3 :float]}]]]\n  ${q}]"
}

fn fs_eval(prog string, walker bool) string {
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

fn test_a_float_mean_or_sum_by_few_groups_folds_the_scans_segments_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-seg-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		g_fa_fsum_off = false
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_seg_off = false
		g_fa_wave_off = false
	}
	// the segment route on one worker too: one part sums a float column read only by [$sum] and
	// mean in its scan unless switched off (fused_agg_fsum_scan_test.v, https://github.com/cx-home/cx-core-code/issues/339 S5)
	g_fa_fsum_off = true
	// a key of few groups whose codes fit an array folds in waves first (fused_agg_wave.v, its own
	// test): off, so the segment route answers
	g_fa_wave_off = true
	path := os.join_path(dir, 'g.csv')
	os.write_file(path, fs_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	seg_cases := [
		'[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]',
		'[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v3 \$r.v3] [group-by \$r.k2] [yield {k2: \$key, n: \$count, s1: [\$sum \$group/v1], s3: [\$sum \$group/v3], m3: [\$math:mean \$group/v3]}]]',
		'[?for [in \$r \$d] [= \$a \$r.v3] [= \$b \$r.v3] [group-by \$r.id4] [yield {id4: \$key, a: [\$math:mean \$group/a], b: [\$sum \$group/b]}]]',
	]
	for q in seg_cases {
		prog := fs_program(path, q)
		g_fused_workers = 0
		walk := fs_eval(prog, true)
		assert !walk.starts_with('ERR '), walk.limit(200)
		for workers in [1, 3, 7] {
			g_fused_workers = workers
			g_fa_seg_off = false
			before_agg := g_fused_agg_runs
			before := g_fa_seg_runs
			fused := fs_eval(prog, false)
			assert g_fused_agg_runs > before_agg, '${q.limit(60)} on ${workers} workers: the aggregate kernels did not answer'
			assert fused == walk, '${q.limit(60)} on ${workers} workers: the segments\' answer differs from the walker\'s'
			assert g_fa_seg_runs == before + 1, '${q.limit(60)} on ${workers} workers: the segment route was not taken'
			// the layout route, as before
			g_fa_seg_off = true
			before_off := g_fa_seg_runs
			laid := fs_eval(prog, false)
			assert laid == walk, '${q.limit(60)} on ${workers} workers, segments off: the layout\'s answer differs'
			assert g_fa_seg_runs == before_off, '${q.limit(60)} on ${workers} workers: g_fa_seg_off took the segment route'
		}
	}
	// a deviation reads the layout: the segment route is not taken
	g_fa_seg_off = false
	dev := fs_program(path, '[?for [in \$r \$d] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, m: [\$math:mean \$group/v3], sd: [\$math:stddev \$group/v3]}]]')
	g_fused_workers = 0
	walk_dev := fs_eval(dev, true)
	g_fused_workers = 3
	before_dev := g_fa_seg_runs
	assert fs_eval(dev, false) == walk_dev, 'stddev: the layout\'s answer differs'
	assert g_fa_seg_runs == before_dev, 'stddev: the segment route was taken'
}

// https://github.com/cx-home/cx-core-code/issues/270 slice 4a (seg_noalloc; H2O g4's shape): a one-part int key whose
// chunks' bounds span at most fa_pack_span values finds a row's group at its value less the least
// bound — the slot map, the groups' seven arrays and the segment offsets sized once before the
// chunk loop — so fa_scan's pass makes and grows no array (g_fa_scan_pass_allocs), re-makes no
// FaIntMap (g_fa_int_widens), opens its groups by index (g_fa_scan_direct_groups) and asks the
// system no page's residency for its own arrays (g_fa_scan_warm; the scratch floor lowered so the
// range's block would be asked about). Means of two int columns and one float column by the key;
// one group holds more than 65,536 rows (RULING SUM-270 (a)'s blocks); 1, 2, 4 and 5 workers; the
// answers are the walker's, byte for byte. g_fa_scan_direct_off: the slot map, as before.
fn fs_csv_g4(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id4,k2,v1,v2,v3'
	mut x := u64(2704)
	for _ in 0 .. rows {
		mut r := []u64{len: 4}
		for k in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[k] = x >> 33
		}
		// one row in three is group 1: ~100,000 rows of 300,000
		id := if r[0] % 3 == 0 { u64(1) } else { r[0] % 100 + 1 }
		sb << '${id},${r[0] % 2},${r[1] % 5 + 1},${r[2] % 15 + 1},${f64(r[3] % 10000000) / 100000.0:.6f}'
	}
	return sb.join('\n') + '\n'
}

fn test_a_narrow_int_key_by_its_chunks_bounds_scans_with_no_allocation_in_the_pass() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-seg-g4-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		g_fa_fsum_off = false
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_seg_off = false
		g_fa_scratch_min = 0
		g_fa_scan_direct_off = false
	}
	// the segment route on one worker too: one part sums a float column read only by [$sum] and
	// mean in its scan unless switched off (fused_agg_fsum_scan_test.v, https://github.com/cx-home/cx-core-code/issues/339 S5)
	g_fa_fsum_off = true
	path := os.join_path(dir, 'g4.csv')
	os.write_file(path, fs_csv_g4(300000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	prog := fs_program(path, '[?for [in \$r \$d] [= \$v1 \$r.v1] [= \$v2 \$r.v2] [= \$v3 \$r.v3] [group-by \$r.id4] [yield {id4: \$key, v1: [\$math:mean \$group/v1], v2: [\$math:mean \$group/v2], v3: [\$math:mean \$group/v3]}]]')
	g_fused_workers = 0
	walk := fs_eval(prog, true)
	assert !walk.starts_with('ERR '), walk.limit(200)
	// 64 KB: a range's block of 60,000 float cells (5 workers) is big enough to be asked about
	g_fa_scratch_min = 64 * 1024
	for workers in [1, 2, 4, 5] {
		g_fused_workers = workers
		g_fa_scan_direct_off = false
		b_agg := g_fused_agg_runs
		b_seg := g_fa_seg_runs
		b_alloc := g_fa_scan_pass_allocs
		b_widen := g_fa_int_widens
		b_warm := g_fa_scan_warm
		b_direct := g_fa_scan_direct_groups
		fused := fs_eval(prog, false)
		assert g_fused_agg_runs > b_agg, '${workers} workers: the aggregate kernels did not answer'
		assert fused == walk, '${workers} workers: the answer differs from the walker\'s'
		assert g_fa_seg_runs == b_seg + 1, '${workers} workers: the segment route was not taken'
		assert g_fa_scan_direct_groups > b_direct, '${workers} workers: no group was opened at its value less the bound (${g_fa_scan_direct_groups - b_direct})'
		assert g_fa_scan_pass_allocs == b_alloc, '${workers} workers: fa_scan\'s pass allocated ${g_fa_scan_pass_allocs - b_alloc} arrays'
		assert g_fa_int_widens == b_widen, '${workers} workers: the int slot map was widened ${g_fa_int_widens - b_widen} times'
		assert g_fa_scan_warm == b_warm, '${workers} workers: fa_scan asked ${g_fa_scan_warm - b_warm} times which pages are resident'
		// the switch: the slot map, as before, the same answer
		g_fa_scan_direct_off = true
		b_off := g_fa_scan_direct_groups
		off := fs_eval(prog, false)
		assert off == walk, '${workers} workers, direct off: the answer differs from the walker\'s'
		assert g_fa_scan_direct_groups == b_off, '${workers} workers: g_fa_scan_direct_off opened groups by index'
	}
}
