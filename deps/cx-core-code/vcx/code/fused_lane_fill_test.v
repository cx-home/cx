module code

import os

// fused_lane_fill_test.v — cx-core-code#309 piece 122 (lane_fill): a lane split's buckets are
// filled through the arrays' memory. fl_lane_buckets (fused_list.v) places each run's kept rows by
// bucket of groups, a worker a range, for fl_lane_split's tasks (TPC-H q01: 6 M rows a column);
// its row loop read and wrote each bucket's fill cursor `fill[b]` by index — a bounds-checked
// array_get and an array_set (a memmove of the element) for every kept row. box-1 arm64, cx build
// --native of column-engine-a/s56b-floor cbeec0dd, q01's query window x20 under sample
// (STREAMS/state/measure/bin/column-engine-a/prof-cea63b/q01.s1.sample.txt): fl_lane_buckets 532
// samples itself, array_set 201 and _platform_memmove 203 under it, on the workers — the bucket
// pass about as long as the folds it feeds (fl_lane_split_run 900).
// Now the row loop reads and writes the cursors through the array's memory (fl_lane_fill_rows),
// the same cursors in the same order: every run's buckets, and so every sum, the walker's bit for
// bit. The answers stay the walker's bytes on 2, 4 and 7 workers for q01's shape, two groups,
// 1,500 groups and groups of negative zeros, with g_fl_lane_fills counting the runs so filled,
// and the same with the switch g_fl_lane_fill_off.

fn flf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn flf_csv(dir string, rows int) string {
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

fn flf_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn flf_q1(p string) string {
	return flf_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn flf_many(p string) string {
	return flf_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn flf_zero(p string) string {
	return flf_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' + '      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

// a summed column and an int column side by side: the int column keeps its run path
fn flf_mixed(p string) string {
	return flf_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'      [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'      [group-by (\$l.s, \$l.f)] [order-by \$key]\n' +
		'      [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n'
}

// two large groups: a bucket a group, each folded into a local
fn flf_two(p string) string {
	return flf_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]]\n' +
		'      [group-by \$l.s] [order-by \$key]\n' +
		'      [yield {s: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

fn test_a_lane_splits_buckets_are_filled_through_the_arrays_memory() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-lane-fill-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_split_min = 0
		g_fl_lane_fill_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// 200,000 rows: several chunks, so a pass on 4 workers scans four ranges
	p := flf_csv(dir, 200000)
	progs := [flf_q1(p), flf_two(p), flf_many(p), flf_zero(p)]
	names := ['q1', 'two', 'many', 'zero']
	g_fl_lane_split_min = 1000
	for pi, prog in progs {
		want := flf_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [2, 4, 7] {
			g_fused_workers = w
			splits0 := g_fl_lane_splits
			fills0 := g_fl_lane_fills
			got := flf_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fl_lane_splits > splits0, '${names[pi]} workers ${w}: the lanes did not fold split by group'
			assert g_fl_lane_fills > fills0, '${names[pi]} workers ${w}: no run\'s buckets were filled through the arrays\' memory'
			// the switch: the indexed cursors, as before — the same answer
			g_fl_lane_fill_off = true
			fills1 := g_fl_lane_fills
			splits1 := g_fl_lane_splits
			off := flf_eval(prog, false)
			g_fl_lane_fill_off = false
			assert off == want, '${names[pi]} workers ${w}: the answer differs with the switch'
			assert g_fl_lane_fills == fills1, '${names[pi]} workers ${w}: the switch did not hold'
			assert g_fl_lane_splits > splits1, '${names[pi]} workers ${w}: with the switch the lanes did not fold split by group'
		}
	}
}
