module code

import os

// fused_join_left_sums_test.v — cx-core-code#270 (H2O join j3 against DuckDB and polars): a
// [$join … as: :records] bound by a [?let] whose every read is [$count $jn] or a [$sum] over one
// field of its records is answered from the probe (fj_probe_sums), with no match pairs and no
// column gathered — as the bound join comprehension of j1 / j2 is (fused_join_sum_test.v). H2O's
// j1q3 reads
//
//   [?let [= $jn [?to-array [$join $x $y {on: "id2", type: :left, as: :records, suffix: "_y"}]]]
//     ({v1: [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]],
//       v2: [$sum [?to-array [?for [in $r $jn] [= $w [$map:get $r "v2"]] [where [!= $w null]] [yield $w]]]],
//       n: [$count $jn]})]
//
// (box-p-pc270u3, core 82021f95, cx build --native, 1e7, all cores: 20.7 ms against polars' 7.8).
// A :left answer is the matched records in left order, then each left row with no match, its
// right fields absent (similar.md §5.1): a left field's float sum adds the matches' cells, then
// the unmatched rows' cells, in RULING SUM-270 (a)'s blocks of that one order — the block the
// matches end in goes on with the first unmatched rows; a right field's present sum adds the
// matches' cells alone. x here has 150,000 rows of which about half match, so the matches end
// inside a block and the unmatched rows fill two more. g_fj_sum_probe counts the joins answered
// from the probe; g_fj_sum_probe_off (and CX_FUSED_JOIN_SUM=0): the gathered columns, as before.

// x: 150,000 rows (k 1 .. 600, an int a, a text b, a float v1); y: 300 rows (k 1 .. 599 odd: the
// keys unique, half of x's keys match), a text e, a float v2
fn fjl_csvs(dir string) (string, string) {
	mut xs := []string{cap: 150001}
	xs << 'k,a,b,v1'
	mut x := u64(270031)
	for i in 0 .. 150000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		xs << '${r[0] % 600 + 1},${i},id${r[1] % 100},${r[1] % 1000}.${r[2] % 1000000:06}'
	}
	mut ys := []string{cap: 301}
	ys << 'k,e,v2'
	for i in 0 .. 300 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << '${i * 2 + 1},y${r % 50},${r % 500}.${r % 997:03}'
	}
	px := os.join_path(dir, 'x.csv')
	py := os.join_path(dir, 'y.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn fjl_prog(px string, py string, jtype string, body string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: \$r.b, v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [\$join \$x \$y {on: "k", type: :${jtype}, as: :records, suffix: "_y"}]]]\n' +
		'    ${body}]]\n'
}

fn fjl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_bound_join_call_read_by_sums_and_counts_is_answered_from_the_probe() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-left-sums-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_sum_probe_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjl_csvs(dir)
	s1 := '[\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]]'
	s2 := '[\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]]'
	h2o := '({v1: ${s1}, v2: ${s2}, n: [\$count \$jn]})'
	// each case: the join's type, the let's body, and whether the probe answers it
	cases := {
		// H2O j1q3: a left join, a left field's sum over every row, a right field's present sum
		// over the matches, the count of every row
		'left':       ['left', h2o, 'probe']
		// the same readers over an inner join (j1q2's shape as a [$join] call)
		'inner':      ['inner', h2o, 'probe']
		// a left join's left field alone: the matches' block goes on with the unmatched rows
		'left-one':   ['left', '(${s1}, [\$count \$jn])', 'probe']
		// a sum of an expression of the field: the gathered columns
		'expr':       ['left', '({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield [* \$r.v1 2.0e0]]]]], n: [\$count \$jn]})', 'gather']
		// the record read: every field gathered
		'record':     ['left', '(${s1}, [\$nth \$jn 1])', 'gather']
		// a semi join: no sums route
		'semi':       ['semi', '(${s1}, [\$count \$jn])', 'gather']
	}
	for name, c in cases {
		prog := fjl_prog(px, py, c[0], c[1])
		want := fjl_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4, 7] {
			g_fused_workers = w
			probe0 := g_fj_sum_probe
			got := fjl_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			if c[2] == 'probe' {
				assert g_fj_sum_probe > probe0, '${name} workers ${w}: the sums were not answered from the probe'
			} else {
				assert g_fj_sum_probe == probe0, '${name} workers ${w}: a read the probe cannot answer was answered from it'
			}
			// switched off: the gathered columns, the same answer
			g_fj_sum_probe_off = true
			off0 := g_fj_sum_probe
			off := fjl_eval(prog, false)
			g_fj_sum_probe_off = false
			assert off == want, '${name} workers ${w}: switched off ${off.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fj_sum_probe == off0, '${name} workers ${w}: switched off, yet the probe answered'
		}
	}
}
