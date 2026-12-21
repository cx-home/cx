module code

import os

// fused_join_keep_test.v — cx-core-code#309 (the column engine for cx pivots; H2O join j1): a
// join bound by a [?let] gathers only the fields the let's readers name. The H2O join programs
// bind the join's records and read two of their nine to thirteen fields:
//
//   [?let [= $jn [?to-array [?for [in $a $x] [in $b $y] [where [= $a.id1 $b.id1]]
//                  [yield {id1: $a.id1, id2: $a.id2, …, v1: $a.v1, id4_y: $b.id4, v2: $b.v2}]]]]
//     ({v1: [$sum [?to-array [?for [in $r $jn] [yield $r.v1]]]],
//       v2: [$sum [?to-array [?for [in $r $jn] [= $w [$map:get $r "v2"]] [where [!= $w null]] [yield $w]]]],
//       n: [$count $jn]})]
//
// and the join kernel gathered every yielded field's column at the matches — nine columns of 10
// million rows for j1q1, the caller waiting on that gather (cell box-p-cea17, cx build --native,
// box-p arm64). When every read of the name in the rest of the let is [$count $jn] or a
// comprehension over it that reads its record only by field ($r.F, [$map:get $r "F"]), the fields
// no reader names are not gathered (g_fj_pruned): a field of a column is read with no effect and
// no refusal, so a record without it answers every such reader the same. Any other read — the
// record itself, the list handed on, a field by a computed name — gathers them all, as before.

fn fjk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// x: 40,000 rows (k 1 .. 600, six more fields); y: 300 rows (k 1 .. 600 by twos: half of x's
// keys match), v2 a float
fn fjk_csvs(dir string) (string, string) {
	mut xs := []string{cap: 40001}
	xs << 'k,a,b,c,d,v1'
	mut x := u64(309021)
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

fn fjk_prog(px string, py string, body string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$xr [\$csv:rows [\$io:open '${px}' \"r\"]]]\n" +
		'      [= \$x [?for [in \$r \$xr] [yield {k: [cast \$r.k :int], a: [cast \$r.a :int], b: \$r.b, c: [cast \$r.c :int], d: \$r.d, v1: [cast \$r.v1 :float]}]]]\n' +
		"      [= \$yr [\$csv:rows [\$io:open '${py}' \"r\"]]]\n" +
		'      [= \$y [?for [in \$r \$yr] [yield {k: [cast \$r.k :int], e: \$r.e, v2: [cast \$r.v2 :float]}]]]\n' +
		'  [?let [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.k \$b.k]] [yield {k: \$a.k, a: \$a.a, b: \$a.b, c: \$a.c, d: \$a.d, v1: \$a.v1, e: \$b.e, v2: \$b.v2}]]]]\n' +
		'    ${body}]]\n'
}

fn test_a_join_bound_by_a_let_gathers_the_fields_its_readers_name() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-join-keep-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	px, py := fjk_csvs(dir)
	// each case: the let's body and whether the join's fields are pruned for it
	cases := {
		// the H2O join programs' readers
		'h2o':      ['({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], v2: [\$sum [?to-array [?for [in \$r \$jn] [= \$w [\$map:get \$r "v2"]] [where [!= \$w null]] [yield \$w]]]], n: [\$count \$jn]})', 'pruned']
		// the count alone: one field is gathered
		'count':    ['[\$count \$jn]', 'pruned']
		// two readers of other fields, a text field among them, grouped
		'grouped':  ['([?to-array [?for [in \$r \$jn] [= \$v \$r.v2] [group-by \$r.e] [order-by \$key] [yield {e: \$key, n: \$count, s: [\$sum \$group/v]}]]], [\$sum [?for [in \$r \$jn] [where [> \$r.c 3]] [yield \$r.a]]])', 'pruned']
		// a reader's nested comprehension reads the record's field too
		'nested':   ['[\$sum [?for [in \$r \$jn] [where [< \$r.a 2000]] [yield [\$sum [?for [in \$i [1, 2]] [yield [* \$i \$r.c]]]]]]]', 'any']
		// every field named: nothing to prune
		'all':      ['[?to-array [?for [in \$r \$jn] [where [< \$r.a 40]] [yield (\$r.k, \$r.a, \$r.b, \$r.c, \$r.d, \$r.v1, \$r.e, \$r.v2)]]]', 'whole']
		// the record itself read: every field gathered
		'record':   ['([\$count \$jn], [?to-array [?for [in \$r \$jn] [where [< \$r.a 40]] [yield \$r]]])', 'whole']
		// the record bound to another name
		'alias':    ['[?to-array [?for [in \$r \$jn] [where [< \$r.a 40]] [= \$q \$r] [yield \$q.d]]]', 'whole']
		// the list handed on whole
		'list':     ['([\$count \$jn], [\$map:keys [\$nth \$jn 1]])', 'whole']
		// the list read by a second generator
		'second':   ['[\$count [?to-array [?for [in \$i [1, 2]] [in \$r \$jn] [where [< \$r.a 40]] [yield \$r.a]]]]', 'whole']
	}
	for name, c in cases {
		prog := fjk_prog(px, py, c[0])
		want := fjk_eval(prog, true)
		assert !want.starts_with('ERR') && !want.contains('CXER'), '${name}: ${want.limit(300)}'
		for w in [1, 4] {
			g_fused_workers = w
			runs0 := g_fused_runs
			pruned0 := g_fj_pruned
			got := fjk_eval(prog, false)
			assert got == want, '${name} workers ${w}: fused answer ${got.limit(200)} differs from the walker\'s ${want.limit(200)}'
			assert g_fused_runs > runs0, '${name} workers ${w}: no fused pass took the join'
			if c[1] == 'pruned' {
				assert g_fj_pruned > pruned0, '${name} workers ${w}: the join gathered fields no reader names'
			} else if c[1] == 'whole' {
				assert g_fj_pruned == pruned0, '${name} workers ${w}: the join dropped fields a reader may read'
			}
		}
	}
}
