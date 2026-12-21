module code

import os

// fused_join_sum_test.v — cx-core-code#270 (H2O join j1 / j2 against DuckDB and polars): a join
// bound by a [?let] whose every read is [$count $jn] or a [$sum] over one field of its records is
// answered from the probe's matches, with no column gathered. The H2O join programs read
//
//   [?let [= $jn [?to-array [?for [in $a $x] [in $b $y] [where [= $a.id1 $b.id1]] [yield {…}]]]]
//     ({v1: [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]],
//       v2: [$sum [?to-array [?for [in $r $jn] [= $w [$map:get $r "v2"]] [where [!= $w null]] [yield $w]]]],
//       n: [$count $jn]})]
//
// and since cx-core-code#309 (fused_join_keep.v) the join gathers only v1 and v2: two columns of
// ~9 million rows for j1q1, which the two sums then read once. On box-p (cell box-p-cea34, core
// 2581a5aa, cx build --native, j1q1 query window) the caller waits on that gather most of the query
// and the workers' top frame is __bzero (the gathered columns' fresh pages, 1121 samples, over
// fj_probe's 849); the two sums are under one main-thread sample a query (cx-core-code#270
// issuecomment-7264977974). DuckDB and polars aggregate over the join without materialising it.
//
// The sum of a field is folded from the side's column at the matches in match order — the
// walker's row order — so the floats add left to right as the walker adds them: the same bytes.
// g_fj_sum_probe counts the joins answered so; g_fj_sum_probe_off (a test's) and
// CX_FUSED_JOIN_SUM=0: the gathered columns, as before. Any read that is not a [$count] or such a
// [$sum] (a field read by another reader, the record, an expression of the field) keeps the gather.

fn fjs_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 40,000 rows (k 1 .. 600, an int field a, a text b, v1 a float with no repeat-friendly
// digits); y: 300 rows (k 1 .. 600 by twos: half of x's keys match), v2 a float
fn fjs_csvs(dir string) (string, string) {
	mut xs := []string{cap: 40001}
	xs << 'k,a,b,v1'
	mut x := u64(270021)
	for i in 0 .. 40000 {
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

fn fjs_prog(px string, py string, body string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: \$r.b, v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, b: \$a.b, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ${body}]]\n'
}

fn test_a_join_read_by_sums_and_counts_is_answered_from_its_matches() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-sum-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_sum_probe_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjs_csvs(dir)
	s1 := '[\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]]'
	s2 := '[\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]]'
	// each case: the let's body and whether the sums are answered from the matches
	cases := {
		// the H2O join programs' readers (j1q1 .. j1q5's shape): a left side's float, a right
		// side's float through the map get and a not-null [where], the count
		'h2o':      ['({v1: ${s1}, v2: ${s2}, n: [\$count \$jn]})', 'probe']
		// one sum alone, no count
		'one':      ['${s1}', 'probe']
		// a sum without [?to-array], by member step on the right side's field
		'bare':     ['([\$sum [?for [in \$r \$jn] [yield \$r.v2]]], [\$count \$jn])', 'probe']
		// an int field's sum (the left fold of ints: no order question): the fold at one worker;
		// at more the probe sums floats only (fj_sum_probe_route), so the gathered columns
		'int':      ['({a: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.a]]]], v1: ${s1}})', 'probe1']
		// a field summed twice
		'twice':    ['(${s1}, ${s1}, [\$count \$jn])', 'probe']
		// a sum of an expression of the field: the gathered columns
		'expr':     ['({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield [* \$r.v1 2.0e0]]]]], n: [\$count \$jn]})', 'gather']
		// a sum behind a [where] on another field: the gathered columns
		'where':    ['[\$sum [?to-array [?for [in \$r \$jn] [where [< \$r.a 2000]] [yield \$r.v1]]]]', 'gather']
		// a sum beside a reader of another kind: the gathered columns
		'other':    ['(${s1}, [?to-array [?for [in \$r \$jn] [where [< \$r.a 40]] [yield \$r.b]]])', 'gather']
		// the record read: every field gathered
		'record':   ['(${s1}, [\$nth \$jn 1])', 'gather']
		// the count alone: no sum to answer (#309's one gathered field)
		'count':    ['[\$count \$jn]', 'gather']
	}
	for name, c in cases {
		prog := fjs_prog(px, py, c[0])
		want := fjs_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			probe0 := g_fj_sum_probe
			got := fjs_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fused_runs > runs0, '${name} workers ${w}: no fused pass took the join'
			if c[1] == 'probe' || (c[1] == 'probe1' && w == 1) {
				assert g_fj_sum_probe > probe0, '${name} workers ${w}: the sums were not answered from the matches'
			} else {
				assert g_fj_sum_probe == probe0, '${name} workers ${w}: a read the matches cannot answer was answered from them'
			}
			// switched off: the gathered columns, the same answer
			g_fj_sum_probe_off = true
			off0 := g_fj_sum_probe
			off := fjs_eval(prog, false)
			g_fj_sum_probe_off = false
			assert off == want, '${name} workers ${w} (off): ${off.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fj_sum_probe == off0, '${name} workers ${w}: counted with the switch off'
		}
	}
}

// a sum of the build side's field folds that side's column at rows in hash order, one row after
// another — over a side larger than g_fj_sum_rand_max rows the workers' gather is faster (H2O
// j5: J1_big's 1e7 rows, 203 ms folded vs 73 gathered, box-p-pc270g), so the join keeps the
// gathered columns; a left side's field (rows in probe order) still folds. The walker's bytes.
fn test_a_sum_of_a_large_build_sides_field_keeps_the_gathered_columns() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-sum-rand-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	rand0 := g_fj_sum_rand_max
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_sum_rand_max = rand0
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjs_csvs(dir)
	s1 := '[\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]]'
	s2 := '[\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]]'
	// y holds 300 rows: over a bound of 100 its field gathers, under 1000 it folds
	cases := [
		['h2o', '({v1: ${s1}, v2: ${s2}, n: [\$count \$jn]})', '100', 'gather'],
		['bare', '([\$sum [?for [in \$r \$jn] [yield \$r.v2]]], [\$count \$jn])', '100', 'gather'],
		['left', '(${s1}, [\$count \$jn])', '100', 'probe'],
		['h2o-under', '({v1: ${s1}, v2: ${s2}, n: [\$count \$jn]})', '1000', 'probe'],
	]
	for c in cases {
		name := c[0]
		prog := fjs_prog(px, py, c[1])
		want := fjs_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		g_fj_sum_rand_max = c[2].int()
		for w in [1, 4] {
			g_fused_workers = w
			probe0 := g_fj_sum_probe
			got := fjs_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			if c[3] == 'probe' {
				assert g_fj_sum_probe > probe0, '${name} workers ${w}: the sums were not answered from the matches'
			} else {
				assert g_fj_sum_probe == probe0, '${name} workers ${w}: a build side over the bound was folded'
			}
		}
		g_fj_sum_rand_max = rand0
	}
}

// the H2O join's let inside a def called twice (fused_join_keep_site_test's shape): the compiled
// tree's when it takes the def — the let's join at the .fcomp site (fcomp_eval_keep), each [$sum]
// reader an .fcomp node of its own, so the sums may be answered from the matches there too
// (FjLet.sites) — the walker's otherwise. Either way the walker's bytes; a reader the tier
// compiles keeps the gather.
fn fjs_def_prog(px string, py string, body string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		'[?def run impure (\$px \$py)\n' +
		'  [?let [= \$xr [\$csv:rows [\$io:open \$px "r"]]]\n' +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: \$r.b, v1: [cast \$r.v1 :float]}]]]\n' +
		'      [= \$yr [\$csv:rows [\$io:open \$py "r"]]]\n' +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'      [= \$ans [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, b: \$a.b, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'        ${body}]]\n' +
		'    \$ans]]\n' +
		"([\$run '${px}' '${py}'], [\$run '${px}' '${py}'])\n"
}

fn test_a_join_in_a_def_read_by_sums_answers_the_walkers_bytes() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-sum-def-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_sum_probe_off = false
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjs_csvs(dir)
	s1 := '[\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]]'
	s2 := '[\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]]'
	cases := {
		'h2o':   '({v1: ${s1}, v2: ${s2}, n: [\$count \$jn]})'
		'other': '(${s1}, [\$nth \$jn 2])'
	}
	for name, body in cases {
		prog := fjs_def_prog(px, py, body)
		want := fjs_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			probe0 := g_fj_sum_probe
			got := fjs_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			if name == 'other' {
				assert g_fj_sum_probe == probe0, '${name} workers ${w}: a record read was answered from the matches'
			}
			println('${name} workers ${w}: ${g_fj_sum_probe - probe0} joins answered from their matches')
		}
		g_fj_sum_probe_off = true
		off0 := g_fj_sum_probe
		off := fjs_eval(prog, false)
		g_fj_sum_probe_off = false
		assert off == want, '${name} (off): ${off.limit(200)} differs from the walker\'s ${want.limit(200)}'
		assert g_fj_sum_probe == off0, '${name}: counted with the switch off'
	}
}
