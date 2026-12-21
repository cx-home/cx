module code

import os

// fused_num_decline_test.v — cx-core-code#309 (the column engine for cx pivots): the int fold
// declines a float operand before it reads a row. A float fold's nested operand ([- 1 $l.disc] in
// TPC-H q1's [* $l.price [- 1 $l.disc]]) is tried on the ints first (fl_flt_operand asks
// fl_arith_num, the compiled kernel's fk_arith_term asks fl_num_of), and fl_num_of read the
// operand's whole column with fl_vec — for a float field a new 512 KB array a chunk, copied and
// thrown away — only to answer none for its kind. In 1 ms samples of TPC-H q1 after the scan read
// its float columns in place (cx build --native, box-p arm64, 16 scan workers, cell box-p-cea12)
// 137 of the workers' 362 allocator samples were those copies. The kind is the column's: the int
// fold asks it first, and the answers are the walker's bytes as before on 1 and 4 workers — q1's
// shape, an int column folded with a float one, an int prefix before the float operand.

fn fnd_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fnd_csv(dir string, rows int) string {
	flags := ['A', 'N', 'R']
	stats := ['F', 'O']
	mut sb := []string{cap: rows + 1}
	sb << 'f,s,d,qty,price,disc,n,k'
	mut x := u64(309013)
	for _ in 0 .. rows {
		mut r := []u64{len: 8}
		for j in 0 .. 8 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		day := '199${r[2] % 9}-0${r[3] % 9 + 1}-1${r[4] % 9}'
		sb << '${flags[r[0] % 3]},${stats[r[1] % 2]},${day},${r[5] % 50 + 1}.5,${f64(r[6] % 10000000) / 100.0:.2f},0.0${r[4] % 10},${r[3] % 1000},k${r[7] % 1500}'
	}
	p := os.join_path(dir, 'li.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	return p
}

fn fnd_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: an int literal folded with a float field inside a float product, twice
fn fnd_q1(p string) string {
	return fnd_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch], c: \$count}]]]]\n'
}

// an int column folded with a float one, and an int fold that stays on the ints beside it
fn fnd_mixed(p string) string {
	return fnd_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$a [* \$l.n \$l.price]] [= \$b [+ [* \$l.n 2] 7]] [= \$c [- [* \$l.n \$l.n] [* \$l.qty \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sa: [\$sum \$group/a], sb: [\$sum \$group/b], sc: [\$sum \$group/c], c: \$count}]]]]\n'
}

// an int prefix before the float operand: the steps before it are the int fold's, as before
fn fnd_prefix(p string) string {
	return fnd_head(p) + '  [?to-array [?for [in \$l \$li] [where [> \$l.n 10]]\n' +
		'      [= \$a [+ \$l.n 3 \$l.n \$l.price]] [= \$b [* [+ \$l.n [- \$l.n 1]] [- 2 \$l.disc] \$l.qty]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sa: [\$sum \$group/a], sb: [\$sum \$group/b], c: \$count}]]]]\n'
}

fn test_the_int_fold_declines_a_float_operand_before_it_reads_a_row() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-num-decline-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fnd_csv(dir, 30000)
	progs := [fnd_q1(p), fnd_mixed(p), fnd_prefix(p)]
	names := ['q1', 'mixed', 'prefix']
	for pi, prog in progs {
		want := fnd_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			g_fl_num_waste = 0
			got := fnd_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			assert g_fl_num_waste == 0, '${names[pi]} workers ${w}: the int fold read ${g_fl_num_waste} float columns whole to decline them'
		}
	}
}
