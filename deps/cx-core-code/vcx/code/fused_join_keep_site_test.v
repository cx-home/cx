module code

import os

// fused_join_keep_site_test.v — cx-core-code#309 (cx pivots H2O joins j1 .. j5, cx build
// --native): the fields a [?let]-bound join's readers name reach the join when the let is the
// compiled tree's or native code's too. Those tiers bind the let's names themselves and hand the
// interpreter the comprehension alone (an .fcomp node, the native 'fcomp' host site), so
// let_value_eval — where the keep hint was set — never ran for them: a `cx build --native`
// executable of j1q1 gathered all nine columns of 9 million joined rows to read two (cell
// box-p-cea21, 1 ms samples: cx.int_bounds under the gather; the two read fields are floats), the
// caller waiting 12 of the query's 31 ms on it, and the piece's switch read the same on and off.
// The .fcomp node a [?let] binds now carries the name and the rest of the let, and both sites set
// the hint around the evaluation (fj_keep_begin; g_fj_keep_sites counts them). The answers stay
// the walker's bytes: the join inside a def called three times (the compiled tree's when it
// takes the def, the walker's otherwise — the hint is set either way), and the switch.

fn fjs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fjs_csvs(dir string) (string, string) {
	mut xs := []string{cap: 40001}
	xs << 'k,a,b,c,d,v1'
	mut x := u64(309037)
	for i in 0 .. 40000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		xs << '${r[0] % 600 + 1},${i},id${r[1] % 100},${r[2] % 7},t${r[3] % 13},${r[1] % 1000}.${r[2] % 100:02}'
	}
	mut ys := []string{cap: 301}
	ys << 'k,e,v2'
	for i in 0 .. 300 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << '${i * 2 + 1},y${r % 50},${r % 500}.${r % 10}'
	}
	px := os.join_path(dir, 'x.csv')
	py := os.join_path(dir, 'y.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

// the H2O join program's let inside a def, called three times
fn fjs_prog(px string, py string, body string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=cbmap]\n" +
		'[?def run impure (\$px \$py)\n' +
		'  [?let [= \$xr [\$csv:rows [\$io:open \$px "r"]]]\n' +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: \$r.b, c: [cast \$r.c :int], d: \$r.d, v1: [cast \$r.v1 :float]}]]]\n' +
		'      [= \$yr [\$csv:rows [\$io:open \$py "r"]]]\n' +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'      [= \$ans [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, b: \$a.b, c: \$a.c, d: \$a.d, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'        ${body}]]\n' +
		'    \$ans]]\n' +
		"([\$run '${px}' '${py}'], [\$run '${px}' '${py}'], [\$run '${px}' '${py}'])\n"
}

fn test_a_let_bound_joins_fields_reach_it_from_a_def() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-keep-site-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_keep_test_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjs_csvs(dir)
	cases := {
		// the H2O join programs' readers, [$map:get] through the programs' alias
		'h2o':   '({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$cbmap:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn]})'
		'count': '[\$count \$jn]'
	}
	for name, body in cases {
		prog := fjs_prog(px, py, body)
		want := fjs_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			pruned0 := g_fj_pruned
			sites0 := g_fj_keep_sites
			got := fjs_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fj_pruned > pruned0, '${name} workers ${w}: the join gathered fields no reader names'
			println('${name} workers ${w}: ${g_fj_pruned - pruned0} joins pruned, ${g_fj_keep_sites - sites0} hints set at a compiled site')
		}
		// the switch: every field gathered, the same bytes
		g_fj_keep_test_off = true
		pruned0 := g_fj_pruned
		sites0 := g_fj_keep_sites
		got := fjs_eval(prog, false)
		g_fj_keep_test_off = false
		assert got == want, '${name} off: fused answer differs from the walker\'s'
		assert g_fj_pruned == pruned0 && g_fj_keep_sites == sites0, '${name} off: a hint was set'
	}
}
