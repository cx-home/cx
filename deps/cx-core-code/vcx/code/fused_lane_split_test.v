module code

import os

// fused_lane_split_test.v — cx-core-code#309 (cx pivots TPC-H q01, cx build --native): the summed-
// only float group columns a grouped pass folds from the chunks' lanes (fused_sum_lanes_test.v)
// fold with the GROUPS split over the workers. A float [$sum] is the walker's left fold from 0.0
// in row order, so a group's adds are one chain; fl_lane_fold ran one worker a COLUMN over every
// kept row — q01 at SF1 on box-p (cell box-p-cea19, core 56f03b2b, 1 ms samples): the 16 scan
// workers ended after 4 ms and the caller then waited 16 of the query's 29 ms on five workers
// (fl_lane_fold 12 ms each, one a summed column, 6 M rows each). fl_lane_split places each run's
// kept rows by bucket of groups (a worker a range) and folds one task a (bucket, column): a
// group's values are added by one task in the same order, so every sum is the walker's bit for
// bit on any worker count, and a column's groups fold on different workers.
// The answers stay the walker's bytes on 2, 4 and 16 workers: q01's shape (six groups), two
// groups, 1,500 groups (buckets of many groups), groups of negative zeros, and a column that is
// an int in some rows beside a summed one (its run path answers, as before).

fn fls_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fls_csv(dir string, rows int) string {
	flags := ['A', 'N', 'R']
	stats := ['F', 'O']
	mut sb := []string{cap: rows + 1}
	sb << 'f,s,d,qty,price,disc,n,k,z'
	mut x := u64(309273)
	for i in 0 .. rows {
		mut r := []u64{len: 8}
		for j in 0 .. 8 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		day := '199${r[2] % 9}-0${r[3] % 9 + 1}-1${r[4] % 9}'
		z := if i % 7 == 0 { '-0.0' } else { '0.0' }
		sb << '${flags[r[0] % 3]},${stats[r[1] % 2]},${day},${r[5] % 50 + 1}.5,${f64(r[6] % 10000000) / 100.0:.2f},0.0${r[4] % 10},${r[3] % 1000},k${r[7] % 1500},${z}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fls_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn fls_q1(p string) string {
	return fls_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn fls_many(p string) string {
	return fls_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn fls_zero(p string) string {
	return fls_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' + '      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

// a summed column and an int column side by side: the int column keeps its run path
fn fls_mixed(p string) string {
	return fls_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'      [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'      [group-by (\$l.s, \$l.f)] [order-by \$key]\n' +
		'      [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n'
}

// two large groups: a bucket a group, each folded into a local
fn fls_two(p string) string {
	return fls_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]]\n' +
		'      [group-by \$l.s] [order-by \$key]\n' +
		'      [yield {s: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

fn test_the_lane_columns_fold_with_the_groups_split_over_the_workers() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-lane-split-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_split_min = 0
	}
	caps_set_all()
	effects_trace_disable()
	// 200,000 rows: several chunks, so a pass on 4 workers scans four ranges
	p := fls_csv(dir, 200000)
	progs := [fls_q1(p), fls_two(p), fls_many(p), fls_zero(p), fls_mixed(p)]
	names := ['q1', 'two', 'many', 'zero', 'mixed']
	g_fl_lane_split_min = 1000
	for pi, prog in progs {
		want := fls_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 2, 4, 16] {
			g_fused_workers = w
			runs0 := g_fused_runs
			lanes0 := g_fl_sum_lanes
			splits0 := g_fl_lane_splits
			got := fls_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			assert g_fl_sum_lanes > lanes0, '${names[pi]} workers ${w}: no summed-only float column folded from its lanes'
			if w > 1 {
				assert g_fl_lane_splits > splits0, '${names[pi]} workers ${w}: the lane columns folded one worker a column'
			} else {
				assert g_fl_lane_splits == splits0, '${names[pi]} on one worker: the groups were split'
			}
		}
	}
	// under the floor of kept rows: one worker a column, as before
	g_fl_lane_split_min = 100000000
	g_fused_workers = 4
	splits0 := g_fl_lane_splits
	got := fls_eval(progs[0], false)
	assert got == fls_eval(progs[0], true), 'q1 under the floor: fused answer differs from the walker'
	assert g_fl_lane_splits == splits0, 'q1 under the floor: the groups were split'
}
