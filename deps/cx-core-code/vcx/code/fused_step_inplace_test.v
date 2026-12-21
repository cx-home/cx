module code

import os

// fused_step_inplace_test.v — cx-core-code#309 (the column engine for cx pivots): a float step
// whose operand is an inner step's own answer writes its answer there. fl_arith_flt made a new
// array for every step of a binding ([* $l.price [- 1 $l.disc]]: one for [- 1 disc], one for the
// product) — at 65,536 rows a chunk each a 512 KB allocation from the heap's large spans, one
// lock for every scan worker and a zero-fill (fl_arith_flt's own allocations: 96 of the 485 ms
// TPC-H q1's scan workers were sampled in, cx build --native, box-p arm64, cell box-p-cea8). The
// inner step's array is nobody else's, and a step is one IEEE operation a row at the same index,
// so the product is written over it: one array a binding, the same f64 values. The walker's bytes
// on 1 and 4 workers: q1's shape (two- and three-step bindings), a fused product, negative zeros.

fn fsi_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fsi_csv(dir string, rows int) string {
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

fn fsi_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {f: \$r.f, s: \$r.s, d: \$r.d, k: \$r.k, qty: [cast \$r.qty :float], price: [cast \$r.price :float], disc: [cast \$r.disc :float], z: [cast \$r.z :float], zs: \$r.z, n: [cast \$r.n :int]}]]]\n'
}

// q1's shape: a [where], two key parts, a plain float column, a two-step float binding
fn fsi_q1(p string) string {
	return fsi_head(p) + '  [?to-array [?for [in \$l \$li] [where [<= \$l.d "1998-09-02"]]\n' +
		'      [= \$q \$l.qty] [= \$dp [* \$l.price [- 1 \$l.disc]]] [= \$ch [* [* \$l.price [- 1 \$l.disc]] [+ 1 \$l.disc]]]\n' +
		'      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], sch: [\$sum \$group/ch],\n' +
		'              aq: [/ [\$sum \$group/q] \$count], c: \$count}]]]]\n'
}

// many small groups, no [where]: most groups hold fewer than group_sum_chunk values
fn fsi_many(p string) string {
	return fsi_head(p) + '  [?to-array [?for [in \$l \$li]\n' +
		'      [= \$q \$l.qty] [= \$dp [- \$l.price [* \$l.price \$l.disc]]]\n' +
		'      [group-by \$l.k] [order-by \$key]\n' +
		'      [yield {k: \$key, sq: [\$sum \$group/q], sdp: [\$sum \$group/dp], c: \$count}]]]]\n'
}

// negative zeros: a group of only -0.0 sums to the walker's 0.0 + -0.0 + …
fn fsi_zero(p string) string {
	return fsi_head(p) + '  [?to-array [?for [in \$l \$li] [where [= \$l.zs "-0.0"]]\n' +
		'      [= \$zz \$l.z] [= \$w [* \$l.z \$l.qty]]\n' + '      [group-by (\$l.f, \$l.s)] [order-by \$key]\n' +
		'      [yield {f: [\$nth \$key 1], s: [\$nth \$key 2], sz: [\$sum \$group/zz], sw: [\$sum \$group/w], az: [/ [\$sum \$group/zz] \$count], c: \$count}]]]]\n'
}

fn test_a_float_step_is_written_into_an_inner_steps_own_answer() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-step-inplace-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	p := fsi_csv(dir, 30000)
	progs := [fsi_q1(p), fsi_many(p), fsi_zero(p)]
	names := ['q1', 'many', 'zero']
	for pi, prog in progs {
		want := fsi_eval(prog, true)
		assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			g_fl_steps_inplace = 0
			got := fsi_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			assert g_fused_runs > runs0, '${names[pi]} workers ${w}: no fused pass took the comprehension'
			if names[pi] == 'q1' {
				assert g_fl_steps_inplace > 0, '${names[pi]} workers ${w}: no float step was written into an inner step\'s answer'
			}
		}
	}
}
