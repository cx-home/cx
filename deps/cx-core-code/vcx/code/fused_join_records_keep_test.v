module code

import os

// fused_join_records_keep_test.v — cx-core-code#270 (H2O join j3): a [?let]-bound
// `[$join A B {… as: :records}]` gathers only the fields the let's readers name, as a bound join
// comprehension does since cx-core-code#309 (fused_join_keep.v). The H2O j1q3 program binds
//
//   [?let [= $jn [?to-array [$join $x $y {on: "id2", type: :left, as: :records, suffix: "_y"}]]]
//     ({v1: [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]],
//       v2: [$sum [?to-array [?for [in $r $jn] [= $w [$cbmap:get $r "v2"]] [where [!= $w null]] [yield $w]]]],
//       n: [$count $jn]})]
//
// and sj_records_gathered gathered all eleven fields' columns at the matches and the unmatched
// left rows — three text columns among them — where the readers name two (cell box-p-pc270f,
// cx build --native, box-p: j3 5.52x the best of DuckDB and polars). The hint names the fields
// for the call (its arguments' identity); a record without the others answers each such reader
// what the whole record answers. Every other read keeps every field. The cases run as the
// walker's [?let] and inside a def called three times (the compiled tree's .fcomp site, the
// route of cx build --native), workers 1 and 4, and with the switch off; every answer the
// walker's bytes.

fn fjr_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 40,000 rows (k 1 .. 600, five more fields); y: 300 rows (k 1 .. 600 by twos: half of x's
// keys match), its e a text, its v2 a float
fn fjr_csvs(dir string) (string, string) {
	mut xs := []string{cap: 40001}
	xs << 'k,a,b,c,d,v1'
	mut x := u64(270031)
	for i in 0 .. 40000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		xs << '${r[0] % 600 + 1},${i},id${r[1] % 100},${r[2] % 7},t${r[3] % 13},${r[1] % 1000}.${r[2] % 100:02}'
	}
	mut ys := []string{cap: 301}
	ys << 'k,b,e,v2'
	for i in 0 .. 300 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ys << '${i * 2 + 1},z${r % 7},y${r % 50},${r % 500}.${r % 10}'
	}
	px := os.join_path(dir, 'x.csv')
	py := os.join_path(dir, 'y.csv')
	os.write_file(px, xs.join('\n') + '\n') or { panic(err) }
	os.write_file(py, ys.join('\n') + '\n') or { panic(err) }
	return px, py
}

fn fjr_loads() string {
	return '[?let [= \$xr [\$csv:rows [\$io:open \$px "r"]]]\n' +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: \$r.b, c: [cast \$r.c :int], d: \$r.d, v1: [cast \$r.v1 :float]}]]]\n' +
		'      [= \$yr [\$csv:rows [\$io:open \$py "r"]]]\n' +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], b: \$r.b, e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n'
}

// the let at the program's top (the walker's [?let]) when `def` is false; else inside a def
// called three times (the compiled tree's [?let], whose join is an .fcomp node)
fn fjr_prog(px string, py string, jtype string, body string, def bool) string {
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=cbmap]\n"
	join := '[?let [= \$jn [?to-array [\$join \$x \$y {on: "k", type: :${jtype}, as: :records, suffix: "_y"}]]]\n        ${body}]'
	if !def {
		return head + "[?let [= \$px '${px}'] [= \$py '${py}']\n" + fjr_loads() + '  ' + join +
			']]\n'
	}
	return head + '[?def run impure (\$px \$py)\n  ' + fjr_loads() + '      [= \$ans ' + join +
		']\n    \$ans]]\n' +
		"([\$run '${px}' '${py}'], [\$run '${px}' '${py}'], [\$run '${px}' '${py}'])\n"
}

fn test_a_let_bound_join_call_gathers_the_fields_its_readers_name() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-records-keep-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fj_keep_test_off = false
		g_fj_sum_probe_off = false
	}
	caps_set_all()
	effects_trace_disable()
	// the gather's read: a join whose every reader is a [$count] or a float [$sum] is answered from
	// the probe with nothing gathered (fused_join_left_sums_test.v), so the probe is off here
	g_fj_sum_probe_off = true
	px, py := fjr_csvs(dir)
	// each case: the let's body and whether the join's fields are pruned for it
	cases := {
		// the H2O j1q3 readers: a left field, a right field by [$map:get], the count
		'h2o':    [
			'({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$cbmap:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn]})',
			'pruned',
		]
		// the count alone: one field is gathered
		'count':  ['[\$count \$jn]', 'pruned']
		// a suffixed right field (y's b is b_y) and a text field, grouped
		'suffix': [
			'[?to-array [?for [in \$r \$jn] [= \$u [\$cbmap:get \$r "b_y"]] [where [!= \$u null]] [= \$v \$r.a] [group-by \$u] [order-by \$key] [yield {b: \$key, n: \$count, s: [\$sum \$group/v]}]]]',
			'pruned',
		]
		// the record itself read: every field gathered
		'record': [
			'([\$count \$jn], [?to-array [?for [in \$r \$jn] [where [< \$r.a 40]] [yield \$r]]])',
			'whole',
		]
		// the list handed on whole
		'list':   ['([\$count \$jn], [\$cbmap:keys [\$nth \$jn 1]])', 'whole']
		// a field no record holds: every field gathered, the walker's answer
		'absent': [
			'[\$count [?to-array [?for [in \$r \$jn] [= \$w [\$cbmap:get \$r "zz"]] [where [!= \$w null]] [yield \$w]]]]',
			'whole',
		]
	}
	for jtype in ['left', 'inner'] {
		for def in [false, true] {
			for name, c in cases {
				tag := '${name} ${jtype}${if def { ' def' } else { '' }}'
				prog := fjr_prog(px, py, jtype, c[0], def)
				want := fjr_eval(prog, true)
				assert !want.starts_with('ERR') && !want.contains('CXER'), '${tag}: ${want.limit(300)}'
				for w in [1, 4] {
					g_fused_workers = w
					runs0 := g_fused_runs
					pruned0 := g_fj_pruned
					got := fjr_eval(prog, false)
					assert got == want, '${tag} workers ${w}: answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
					assert g_fused_runs > runs0, '${tag} workers ${w}: no hash kernel took the join'
					if c[1] == 'pruned' {
						assert g_fj_pruned > pruned0, '${tag} workers ${w}: the join gathered fields no reader names'
					} else {
						assert g_fj_pruned == pruned0, '${tag} workers ${w}: the join dropped fields a reader may read'
					}
				}
				// the switch: every field gathered, the same bytes
				g_fj_keep_test_off = true
				pruned0 := g_fj_pruned
				got := fjr_eval(prog, false)
				g_fj_keep_test_off = false
				assert got == want, '${tag} off: answer differs from the walker\'s'
				assert g_fj_pruned == pruned0, '${tag} off: fields were dropped'
			}
		}
	}
}
