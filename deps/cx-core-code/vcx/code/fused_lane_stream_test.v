module code

import os

// fused_lane_stream_test.v — cx-core-code#273 slice 3 re-designed (P3r, design-core273c 15:11 ET
// 12-02, issuecomment-7357340155): the worker that scans a range folds it, in cache. TPC-H q01
// scanned its ranges keeping every summed float column's lane (240 MB at SF1), bucketed the kept
// rows by group (fl_lane_buckets, 14 % of the wall), then added each (group, column) as one chain
// (32 %). Now pass 1 reads the keys and the [where] only and keeps each chunk's groups and
// selection off the heap; a prefix over the ranges gives each (range, group) the ordinal of its
// first value; pass 2 computes the summed columns' vectors a chunk at a time (one chunk's lanes a
// worker, reused) and adds them into the group's open RULING SUM-270 (a) block (65,536 values),
// keeping only each group's values before its first block boundary in the range (its head); the
// stitch continues a range's open block over the next ranges' heads, one independent task a block
// that crosses a range edge. The sums are SUM-270's bytes at any worker count, so the answers are
// the walker's on 1, 4 and 18 workers for q01's shape, two groups, negative zeros, an int column
// beside the floats and 1,500 groups (more than fl_stream_keys_max: today's route); no pass
// buckets its kept rows (g_fl_lane_bucket_calls); the lane bytes held stay under t x one chunk's
// vectors + the heads (g_fl_stream_peak <= g_fl_stream_bound); the heap bytes the pass allocates
// do not grow with the chunks (g_fl_stream_heap at 600,000 and 1,200,000 rows); and the longest
// run of adds after the scan is under 65,536 x (the ranges a group has no boundary in + 1)
// (g_fl_stream_chain < g_fl_stream_chain_cap). CX_FUSED_LANE_STREAM=0 / g_fl_lane_stream_off:
// today's route.

fn fst_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fst_csv(dir string, rows int) string {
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

fn fst_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn fst_q1(p string) string {
	return fst_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' + '      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' + '              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn fst_many(p string) string {
	return fst_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn fst_zero(p string) string {
	return fst_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' + '      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

// a summed column and an int column side by side: the int column keeps its run path
fn fst_mixed(p string) string {
	return fst_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'      [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'      [group-by (\$l.s, \$l.f)] [order-by \$key]\n' + '      [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n'
}

// two large groups: a bucket a group, each folded into a local
fn fst_two(p string) string {
	return fst_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]]\n' +
		'      [group-by \$l.s] [order-by \$key]\n' +
		'      [yield {s: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

fn test_the_float_folds_follow_the_scan() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lane-stream-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_stream_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// 1,200,000 rows: more chunks than 18 workers
	p := fst_csv(dir, 1200000)
	progs := [fst_q1(p), fst_two(p), fst_zero(p), fst_mixed(p),
		fst_many(p)]
	names := ['q1', 'two', 'zero', 'mixed', 'many']
	for pi, prog in progs {
		want := fst_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4, 18] {
			g_fused_workers = w
			streams0 := g_fl_lane_streams
			buckets0 := g_fl_lane_bucket_calls
			got := fst_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			if names[pi] == 'many' {
				continue
			}
			assert g_fl_lane_streams > streams0, '${names[pi]} workers ${w}: the float folds waited for the scan'
			assert g_fl_lane_bucket_calls == buckets0, '${names[pi]} workers ${w}: the kept rows were bucketed after the scan (fl_lane_buckets)'
			assert g_fl_stream_peak > 0, '${names[pi]} workers ${w}: no chunk held lane values'
			assert g_fl_stream_peak <= g_fl_stream_bound, '${names[pi]} workers ${w}: the lanes and heads held ${g_fl_stream_peak} bytes, past t x one chunk + the heads ${g_fl_stream_bound}'
			assert g_fl_stream_chain < g_fl_stream_chain_cap, '${names[pi]} workers ${w}: ${g_fl_stream_chain} adds in one chain after the scan, not under ${g_fl_stream_chain_cap}'
			if names[pi] == 'two' && w == 4 {
				// two groups of ~150,000 kept rows a range: a boundary in every range
				assert g_fl_stream_bound < g_fl_stream_total, '${names[pi]} workers ${w}: the bound ${g_fl_stream_bound} is not under the lanes ${g_fl_stream_total}'
				assert g_fl_stream_chain < 65536, '${names[pi]} workers ${w}: ${g_fl_stream_chain} adds in one chain with a boundary in every range'
			}
		}
		// the switch: the ranges and the fold after them, the same answer
		g_fused_workers = 4
		g_fl_lane_stream_off = true
		streams1 := g_fl_lane_streams
		off := fst_eval(prog, false)
		g_fl_lane_stream_off = false
		assert off == want, '${names[pi]}: the answer differs with the switch'
		assert g_fl_lane_streams == streams1, '${names[pi]}: the switch did not hold'
	}
	// the heap bytes the pass allocates do not grow with the chunks: q1's shape at 600,000 and at
	// 1,200,000 rows (10 and 19 chunks) on 4 workers, a reading with no collection inside the pass
	g_fused_workers = 4
	half := fst_csv2(dir, 600000)
	mut heaps := []i64{}
	for q in [fst_q1(half), fst_q1(p)] {
		mut h := i64(-1)
		for _ in 0 .. 4 {
			gc_collect()
			fst_eval(q, false)
			h = g_fl_stream_heap
			if h >= 0 {
				break
			}
		}
		assert h >= 0, 'q1: every reading of the pass had a collection inside it'
		heaps << h
	}
	assert heaps[1] - heaps[0] < 9 * 16384, 'q1: the pass allocated ${heaps[0]} bytes on the heap at 10 chunks and ${heaps[1]} at 19 (more than 16 KB a chunk)'
}

// fst_csv2 is fst_csv in a file of its own
fn fst_csv2(dir string, rows int) string {
	sub := os.join_path(dir, 'half')
	os.mkdir_all(sub) or { panic(err) }
	return fst_csv(sub, rows)
}
