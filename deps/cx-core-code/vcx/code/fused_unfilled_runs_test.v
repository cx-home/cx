module code

import os

// fused_unfilled_runs_test.v — cx-core-code#273 piece 155 (unfilled_runs): a grouping's runs and
// their buckets are taken from the heap unfilled. fl_scan (fused_list.v) copied each chunk's kept
// rows' groups (FlRun.gid) and places (FlRun.sel) with clone — a heap array zero-filled and then
// copied over — and fl_lane_fill_rows (fl_lane_buckets) made each run's bucket rows (idx) and
// groups (gg) zero-filled although its cursors write every one of them. box-1 arm64 q01 x20
// (prof-ce273p, core bf208b45e): __bzero 155 + 24 under array_clone_to_depth < fl_scan and 62 + 7
// under fl_lane_fill_rows, of the query's 3,507 self samples. Piece 154 (run_arena) took the
// copies from fresh blocks instead and lost (their pages faulted in); 155 keeps the heap's spans
// and drops only the zero fill. The answers stay the walker's bytes on 2, 4 and 7 workers for
// q01's shape, two groups, 1,500 groups and groups of negative zeros, with g_fl_unfilled_runs
// counting the arrays so taken, and the same with the switch g_fl_unfilled_runs_off.

fn fur_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fur_csv(dir string, rows int) string {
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

fn fur_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn fur_q1(p string) string {
	return fur_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn fur_many(p string) string {
	return fur_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn fur_zero(p string) string {
	return fur_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' + '      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

// a summed column and an int column side by side: the int column keeps its run path
fn fur_mixed(p string) string {
	return fur_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'      [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'      [group-by (\$l.s, \$l.f)] [order-by \$key]\n' +
		'      [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n'
}

// two large groups: a bucket a group, each folded into a local
fn fur_two(p string) string {
	return fur_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]]\n' +
		'      [group-by \$l.s] [order-by \$key]\n' +
		'      [yield {s: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

fn test_a_runs_and_their_buckets_are_taken_unfilled() {
	// cx-core-code#273 P3r: this test pins today's route — the lanes kept for the fold after the
	// scan (the streamed fold: fused_lane_stream_test.v)
	g_fl_lane_stream_off = true
	defer {
		g_fl_lane_stream_off = false
	}
	dir := os.join_path(os.temp_dir(), 'cx-fused-unfilled-runs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_lane_split_min = 0
		g_fl_unfilled_runs_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// 200,000 rows: several chunks, so a pass on 4 workers scans four ranges
	p := fur_csv(dir, 200000)
	progs := [fur_q1(p), fur_two(p), fur_many(p), fur_zero(p), fur_mixed(p)]
	names := ['q1', 'two', 'many', 'zero', 'mixed']
	g_fl_lane_split_min = 1000
	for pi, prog in progs {
		want := fur_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [2, 4, 7] {
			g_fused_workers = w
			n0 := g_fl_unfilled_runs
			got := fur_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fl_unfilled_runs > n0, '${names[pi]} workers ${w}: no run array was taken unfilled'
			// the switch: clones and zero-filled buckets, as before — the same answer
			g_fl_unfilled_runs_off = true
			n1 := g_fl_unfilled_runs
			off := fur_eval(prog, false)
			g_fl_unfilled_runs_off = false
			assert off == want, '${names[pi]} workers ${w}: the answer differs with the switch'
			assert g_fl_unfilled_runs == n1, '${names[pi]} workers ${w}: the switch did not hold'
		}
	}
}
