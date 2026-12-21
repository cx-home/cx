module code

import os

// fused_sum_lanes_test.v — cx-core-code#309 (the column engine for cx pivots), piece 2: a grouped
// comprehension whose rest only sums a float group column, TPC-H q1's shape,
//
//   [?for [in $l $li] [where [<= $l.d "1998-09-02"]] [= $q $l.qty] [= $dp [* $l.price [- 1 $l.disc]]]
//         [group-by ($l.f, $l.s)] [order-by $key]
//         [yield {… [$sum $group/q] [$sum $group/dp] [/ [$sum $group/q] $count] …}]]
//
// keeps no run of the column per group. Each scanned chunk leaves its float lane and its kept
// rows' groups (FlRun), and the column folds once, in row order, into one f64 a group — the
// walker's left fold from 0.0 over the group's values, bit for bit. Before, every kept value was
// appended to its group's run on the scanning worker (FlCol.push) and appended again, value by
// value, when the workers' ranges merged (FlCol.append_run): at TPC-H SF1 (6 M rows, 5 summed
// columns) the merge alone was half of q1's query time, one thread a group. The float steps of a
// binding ([* $l.price [- 1 $l.disc]]) run on raw lanes, one step a pass as before — and a float
// product written as an operand of + / - ([- $l.price [* $l.price $l.disc]]) is ONE fused step,
// as the walker answers it since RULING FMA-1 (a) (fused_arith.v): the grouped pass rounded the
// product first, a last-place difference from the walker in the sums ('many' below).
// The answers stay the walker's bytes on 1 and 4 workers: few large groups, many small ones (under
// group_sum_chunk values), a grouping with no [where], negative zeros, and a column that is an int
// in some rows (the run path answers, as before).

fn fsl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fsl_csv(dir string, rows int) string {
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

fn fsl_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn fsl_q1(p string) string {
	return fsl_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn fsl_many(p string) string {
	return fsl_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn fsl_zero(p string) string {
	return fsl_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' + '      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

// a summed column and an int column side by side: the int column keeps its run path
fn fsl_mixed(p string) string {
	return fsl_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 100]]\n' +
		'      [= \$q \$l.qty] [= \$m \$l.n] [= \$w [* \$l.n \$l.qty]]\n' +
		'      [group-by (\$l.s, \$l.f)] [order-by \$key]\n' +
		'      [yield {s: [\$nth \$key 1], f: [\$nth \$key 2], sq: [\$sum \$group/q], sm: [\$sum \$group/m], sw: [\$sum \$group/w], c: \$count}]]]]\n'
}

fn test_a_summed_only_float_column_folds_in_row_order_with_no_run_per_group() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-sum-lanes-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fsl_csv(dir, 30000)
	progs := [fsl_q1(p), fsl_many(p), fsl_zero(p), fsl_mixed(p)]
	names := ['q1', 'many', 'zero', 'mixed']
	for pi, prog in progs {
		want := fsl_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			g_fl_sum_lanes = 0
			g_fl_fold_boxed = 0
			got := fsl_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			assert g_fl_sum_lanes > 0, '${names[pi]} workers ${w}: no summed-only float column folded on a row-order lane'
			assert g_fl_fold_boxed == 0, '${names[pi]} workers ${w}: ${g_fl_fold_boxed} folds boxed their run for group_sum_partial'
		}
	}
}
