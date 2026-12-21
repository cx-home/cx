module code

import os

// fused_fold_typed_test.v — cx-core-code#273 / #270 (cx pivots native against DuckDB and polars):
// the column engine's first piece. A grouped comprehension whose rest only sums its group columns,
// TPC-H q1's shape,
//
//   [?for [in $l $li] [where [<= $l.d "1998-09-02"]] [= $q $l.qty] [= $dp [* $l.price [- 1 $l.disc]]]
//         [= $n $l.n] [group-by ($l.f, $l.s)] [order-by $key]
//         [yield {… [$sum $group/q] [$sum $group/dp] [$sum $group/n] [/ [$sum $group/q] $count] …}]]
//
// folds each summed-only column (FlCol.fold, every group_sum_chunk values) on its own lane — an f64
// left fold from 0.0 for a float column, a checked i64 fold for an int column — and never boxes a
// value as a node for the walker's group_sum_partial. Before the fix every fold boxed its run
// (fl_nodes) and summed it through the builtin's per-value classification: at TPC-H SF1 (6 M rows,
// 5 summed columns) that is q1's query time, 3.9 s of 4.2 s on one x86 core. The answers stay the
// walker's bytes on 1 and 4 workers.

fn fft_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fft_csv(dir string, rows int) string {
	flags := ['A', 'N', 'R']
	stats := ['F', 'O']
	mut sb := []string{cap: rows + 1}
	sb << 'f,s,d,qty,price,disc,n'
	mut x := u64(273270)
	for _ in 0 .. rows {
		mut r := []u64{len: 7}
		for j in 0 .. 7 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		day := '199${r[2] % 9}-0${r[3] % 9 + 1}-1${r[4] % 9}'
		sb << '${flags[r[0] % 3]},${stats[r[1] % 2]},${day},${r[5] % 50 + 1}.0,${f64(r[6] % 10000000) / 100.0:.2f},0.0${r[4] % 10},${r[3] % 1000}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fft_prog(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], n: [cast \$r.n :int]}]]]\n' +
		'  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$n \$l.n]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sn: [\$sum \$group/n],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

fn test_a_grouped_sum_folds_its_float_and_int_columns_on_their_own_lanes_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-fold-typed-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	prog := fft_prog(fft_csv(dir, 30000))
	want := fft_eval(prog, true)
	assert !want.starts_with('ERR'), want
	assert want.contains('sdp'), want
	for w in [1, 4] {
		g_fused_workers = w
		runs0 := g_fused_runs
		g_fl_fold_boxed = 0
		g_fl_fold_typed = 0
		got := fft_eval(prog, false)
		assert got == want, 'workers ${w}: fused answer differs from the walker'
		assert g_fused_runs > runs0, 'workers ${w}: no fused pass took the comprehension'
		assert g_fl_fold_typed > 0, 'workers ${w}: no summed-only column folded on its own lane'
		assert g_fl_fold_boxed == 0, 'workers ${w}: ${g_fl_fold_boxed} folds boxed their run for group_sum_partial'
	}
}
