module code

import os

// fused_order_post_test.v — cx-core-code#309 (the column engine for cx pivots): a grouping whose
// [order-by] reads a name bound after the group-by through a field, or a map read of the key, is
// answered by the aggregate kernels. TPC-H q03 groups its kept lines by order key, binds
// [= $o [$map:get $open $key]] and orders by `$revenue desc $o.o_orderdate`: the kernels' plan
// took an order key only as an output they fold (fa_out_of), so the one key `$o.o_orderdate` left
// the whole comprehension to the grouped pass — a second scan of lineitem's 6 million rows on the
// workers and 11,620 group frames sorted by the walker on the caller's thread (29 + 32 of the
// caller's 84 query ms, cell box-p-cea16, cx build --native, box-p arm64), where the kernels group
// the 30,000 kept rows alone.
//
// Such a key is a post output (fa_post_reads: the key, a name bound after the group-by, a name
// from outside, a literal, a [$map:get] of those), evaluated for every group before the sort as
// the names bound after the group-by are. The answers stay the walker's bytes on 1 and 4 workers:
// the key second behind a count full of ties, the key first, descending, a map read as the key
// itself, q03's shape ([where]s and a computed binding before the grouping, a limit after the
// order); an order whose lookup misses for one group, and a yield that binds its own names
// ([?let]), are left to the walker as before.

fn fop_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// li.csv: 60,000 lines over 9,000 order keys (ok), a value and a flag; ord.csv: each order key
// once with a date of 40 distinct days (ties) and a priority; ord1.csv the same less one key
fn fop_csv(dir string) (string, string, string) {
	mut li := []string{cap: 60001}
	li << 'ok,v,f'
	mut x := u64(309016)
	for _ in 0 .. 60000 {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		li << '${r[0] % 9000 + 1},${r[1] % 1000}.${r[2] % 100:02},${r[2] % 4}'
	}
	mut od := []string{cap: 9001}
	mut od1 := []string{cap: 9001}
	od << 'k,d,p'
	od1 << 'k,d,p'
	for k in 1 .. 9001 {
		x = x * 6364136223846793005 + 1442695040888963407
		day := int((x >> 33) % 40)
		row := '${k},1995-${day / 20 + 2:02}-${day % 20 + 1:02},${(x >> 40) % 5}'
		od << row
		if k != 4321 {
			od1 << row
		}
	}
	pl := os.join_path(dir, 'li.csv')
	po := os.join_path(dir, 'ord.csv')
	p1 := os.join_path(dir, 'ord1.csv')
	os.write_file(pl, li.join('\n') + '\n') or { panic(err) }
	os.write_file(po, od.join('\n') + '\n') or { panic(err) }
	os.write_file(p1, od1.join('\n') + '\n') or { panic(err) }
	return pl, po, p1
}

fn fop_head(pl string, po string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$r0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n" +
		'      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], v: [cast \$r.v :float], f: [cast \$r.f :int]}]]]\n' +
		"      [= \$r1 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n" +
		'      [= \$ords [?for [in \$r \$r1] [yield {k: [cast \$r.k :int], d: \$r.d, p: [cast \$r.p :int]}]]]\n' +
		'      [= \$open [?for-map [in \$o \$ords] [yield-map \$o.k \$o]]]\n' +
		'      [= \$days [?for-map [in \$o \$ords] [yield-map \$o.k \$o.d]]]\n'
}

// the grouping: `pre` the clauses before the group-by, `tail` the order and what follows it
fn fop_prog(h string, pre string, tail string) string {
	return h + '  [?to-array [?for [in \$l \$li] ${pre}\n' + '      [group-by \$l.ok]\n' +
		'      [= \$o [\$map:get \$open \$key]] [= \$rev [\$sum \$group/v]]\n' + '      ${tail}]]]\n'
}

fn test_an_order_by_a_name_bound_after_the_group_by_is_the_aggregate_kernels() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-order-post-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	caps_set_all()
	effects_trace_disable()
	pl, po, p1 := fop_csv(dir)
	h := fop_head(pl, po)
	h1 := fop_head(pl, p1)
	plain := '[= \$v \$l.v]'
	yld := '[yield {k: \$key, rev: \$rev, d: \$o.d, p: \$o.p, c: \$count}]'
	progs := [
		// the key second, behind a count full of ties
		fop_prog(h, plain, '[order-by \$count desc \$o.d] ${yld}'),
		// the key first, descending, the order key behind it; a limit
		fop_prog(h, plain, '[order-by \$o.d desc \$key] [limit 50] ${yld}'),
		// two fields of the bound name
		fop_prog(h, plain, '[order-by \$o.p \$o.d desc \$rev] ${yld}'),
		// a map read of the key as the order key itself
		fop_prog(h, plain, '[order-by [\$map:get \$days \$key] \$rev desc] [limit 100] ${yld}'),
		// q03's shape: [where]s and a computed binding before the grouping, a limit after the order
		fop_prog(h, '[where [= \$l.f 1]] [where [\$present [\$map:get \$open \$l.ok]]] [= \$v [* \$l.v [- 1 0.5e0]]]',
			'[order-by \$rev desc \$o.d] [limit 10] ${yld}'),
		// one group's lookup misses: the walker's to answer
		fop_prog(h1, plain, '[order-by \$count desc \$o.d] ${yld}'),
		// a yield that binds its own names: the walker's order, as before
		fop_prog(h, plain, '[order-by \$count desc \$o.d] [yield [?let [= \$n \$count] {k: \$key, n: \$n, d: \$o.d}]]'),
	]
	names := ['key-second', 'key-first-desc', 'two-fields', 'map-read', 'q03-shape', 'lookup-misses',
		'yield-let']
	// whether the aggregate kernels answer the program, ordering by a post output
	posts := [true, true, true, true, true, false, false]
	for pi, prog in progs {
		want := fop_eval(prog, true)
		if pi != 5 {
			assert !want.starts_with('ERR'), '${names[pi]}: ${want}'
		}
		for w in [1, 4] {
			g_fused_workers = w
			agg0 := g_fused_agg_runs
			g_fa_order_posts = 0
			got := fop_eval(prog, false)
			assert got == want, '${names[pi]} workers ${w}: fused answer differs from the walker'
			if posts[pi] {
				assert g_fused_agg_runs > agg0, '${names[pi]} workers ${w}: the aggregate kernels did not answer it'
				assert g_fa_order_posts > 0, '${names[pi]} workers ${w}: the groups were not ordered by a post output'
			} else {
				assert g_fa_order_posts == 0, '${names[pi]} workers ${w}: an order the walker answers was read by the kernels'
			}
		}
	}
}
