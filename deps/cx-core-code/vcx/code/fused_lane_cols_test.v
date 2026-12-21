module code

import os

// fused_lane_cols_test.v — cx-core-code#309 piece 123 (lane_cols): when every bucket of a lane
// split is one group, one task a bucket folds all of its lane columns in one walk of its rows.
// fl_lane_split (fused_list.v) folds the summed-only float columns one task a (bucket, column):
// TPC-H q01's four groups and five summed columns are twenty tasks over every kept worker, each
// task reading its bucket's row list again — box-1 arm64, cx build --native of
// column-engine-a/lane-fill-r56 1bf826b4, q01's query window x20
// (STREAMS/state/measure/bin/column-engine-a/prof-cea66/q01.s1.sample.txt): fl_lane_split 193 of
// the caller's 356 samples, about 93 of them waiting on the workers beyond its own two tasks.
// Now, with a group a bucket, each bucket is one task (fl_lane_cols_run): every row of the bucket
// read once, each column's value added to that column's own sum — each (group, column)'s adds the
// same chain in the same row order, so every sum is the walker's bit for bit. The answers stay
// the walker's bytes on 2, 4 and 7 workers for q01's shape, two groups and groups of negative
// zeros (a group a bucket when the workers are as many as the groups; else buckets of several
// groups, a task a column, as before), and 1,500 groups,
// with g_fl_lane_cols counting the passes so folded, and the same with the switch
// g_fl_lane_cols_off.

fn flc_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn flc_csv(dir string, rows int) string {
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

fn flc_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn flc_q1(p string) string {
	return flc_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn flc_many(p string) string {
	return flc_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn flc_zero(p string) string {
	return flc_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' + '      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

// a summed column and an int column side by side: the int column keeps its run path
fn flc_mixed(p string) string {
	return flc_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'      [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'      [group-by (\$l.s, \$l.f)] [order-by \$key]\n' +
		'      [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n'
}

// two large groups: a bucket a group, each folded into a local
fn flc_two(p string) string {
	return flc_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]]\n' +
		'      [group-by \$l.s] [order-by \$key]\n' +
		'      [yield {s: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

fn test_a_lane_splits_one_group_buckets_fold_every_column_in_one_walk() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-lane-cols-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_split_min = 0
		g_fl_lane_cols_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// 200,000 rows: several chunks, so a pass on 4 workers scans four ranges
	p := flc_csv(dir, 200000)
	progs := [flc_q1(p), flc_two(p), flc_zero(p), flc_many(p)]
	names := ['q1', 'two', 'zero', 'many']
	// the groups of each: a bucket a group when the workers are as many (fl_lane_split's `one`)
	ngroups := [6, 2, 6, 1500]
	g_fl_lane_split_min = 1000
	for pi, prog in progs {
		want := flc_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [2, 4, 7] {
			g_fused_workers = w
			splits0 := g_fl_lane_splits
			cols0 := g_fl_lane_cols
			got := flc_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fl_lane_splits > splits0, '${names[pi]} workers ${w}: the lanes did not fold split by group'
			if ngroups[pi] > w {
				// buckets of several groups: a task a (bucket, column), as before
				assert g_fl_lane_cols == cols0, '${names[pi]} workers ${w}: buckets of several groups folded a bucket a task'
			} else {
				assert g_fl_lane_cols > cols0, '${names[pi]} workers ${w}: the one-group buckets did not fold every column in one walk'
			}
			// the switch: a task a (bucket, column), as before — the same answer
			g_fl_lane_cols_off = true
			cols1 := g_fl_lane_cols
			off := flc_eval(prog, false)
			g_fl_lane_cols_off = false
			assert off == want, '${names[pi]} workers ${w}: the answer differs with the switch'
			assert g_fl_lane_cols == cols1, '${names[pi]} workers ${w}: the switch did not hold'
		}
	}
}
