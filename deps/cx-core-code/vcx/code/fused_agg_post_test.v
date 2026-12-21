module code

import os

// fused_agg_post_test.v — cx-core-code#163 (cx pivots TPC-H, cx interpreted): a binding after the
// group-by that reads only $key and names from outside the comprehension — TPC-H q10's record
// lookup [= $c [$map:get $cust $key]] — and yield fields that read it ($c.c_name, [$map:get $names
// $c.c_nationkey]) are answered by the aggregate kernels (fused_agg.v): each evaluated per group as
// the walker evaluates it, the binding for every group, the yield's fields for the groups the
// [order-by] and [limit] keep.
//
// TPC-H q10 at SF1 on box-p (box-p-B163t3, head 00559bb7f): 276.4 ms against pandas' 190.9 (1.45x).
// With the [limit] taken by the kernels (box-p/163-q10-agg-limit) the query still left them at
// fa_why(353), the binding's [$map:get …] call, so every group ran through the grouped pass's row
// kernels (box-p-B2q10ab: 275.0 ms, no gain); the same grouping in the kernels took 11 ms.

fn fapost_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,p,d,f'
	mut x := u64(163100)
	for _ in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${r[0] % 5000 + 1},${r[1] % 90000 + 100}.${r[1] % 97 + 2},0.0${r[2] % 10},${['R', 'N', 'N'][r[3] % 3]}'
	}
	return sb.join('\n') + '\n'
}

fn fapost_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_lookup_by_key_after_the_group_by_runs_in_the_aggregate_kernels() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-post-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, fapost_csv(40000)) or { panic(err) }
	// the orders (each order key once) and the customers (each customer key once)
	po := os.join_path(dir, 'o.csv')
	mut ob := ['ok,ck']
	for k in 1 .. 2500 {
		ob << '${k},${(k * 7919) % 1300 + 1}'
	}
	os.write_file(po, ob.join('\n') + '\n') or { panic(err) }
	pc := os.join_path(dir, 'c.csv')
	mut cb := ['ck,nm,bal,nk']
	for k in 1 .. 1301 {
		cb << '${k},Customer#${k:09},${(k * 37) % 9000 - 999}.${k % 89 + 10},${k % 7}'
	}
	os.write_file(pc, cb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], p: [cast \$r.p :float], d: [cast \$r.d :float], f: \$r.f}]]]\n      [= \$o0 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n      [= \$os [?for [in \$r \$o0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int]}]]]\n      [= \$q4 [?for-map [in \$r \$os] [yield-map \$r.ok \$r.ck]]]\n      [= \$c0 [\$csv:rows [\$io:open '${pc}' \"r\"]]]\n      [= \$cs [?for [in \$r \$c0] [yield {ck: [cast \$r.ck :int], nm: \$r.nm, bal: [cast \$r.bal :float], nk: [cast \$r.nk :int]}]]]\n      [= \$cust [?for-map [in \$c \$cs] [yield-map \$c.ck \$c]]]\n      [= \$nk [?for-map [in \$c \$cs] [yield-map \$c.ck \$c.nk]]]\n      [= \$names {0: \"ALGERIA\", 1: \"ARGENTINA\", 2: \"BRAZIL\", 3: \"CANADA\", 4: \"EGYPT\", 5: \"ETHIOPIA\", 6: \"FRANCE\"}]\n"
	cases := {
		// q10's shape: the record lookup by $key bound after the barrier, the sum, ordered
		// descending, the first 20, the yield reading the record's fields and a lookup of one
		'q10':       '[?to-array [?for [in \$l \$li] [where [= \$l.f "R"]] [where [\$present [\$map:get \$q4 \$l.ok]]]
				[= \$rev [* \$l.p [- 1 \$l.d]]] [group-by [\$map:get \$q4 \$l.ok]]
				[= \$c [\$map:get \$cust \$key]] [= \$revenue [\$sum \$group/rev]]
				[order-by \$revenue desc] [limit 20]
				[yield {ck: \$key, name: \$c.nm, revenue: \$revenue, bal: \$c.bal, nation: [\$map:get \$names \$c.nk]}]]]'
		// every group (no [limit]), ordered by the key; the record itself a field
		'all':       '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$q4 \$l.ok]]] [= \$q \$l.p]
				[group-by [\$map:get \$q4 \$l.ok]] [= \$c [\$map:get \$cust \$key]]
				[order-by \$key] [yield {ck: \$key, n: \$count, s: [\$sum \$group/q], cust: \$c}]]]'
		// a lookup in the yield alone, no binding after the barrier
		'yield-only': '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$q4 \$l.ok]]] [= \$q \$l.p]
				[group-by [\$map:get \$q4 \$l.ok]] [order-by [\$max \$group/q] desc] [take 5]
				[yield {ck: \$key, top: [\$max \$group/q], nation: [\$map:get \$names [\$map:get \$nk \$key]]}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fapost_eval(prog, true)
			before := g_fused_agg_runs
			fused := fapost_eval(prog, false)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_agg_runs > before, '${name} on ${workers}: the aggregate kernels did not answer the grouping'
		}
	}
}

// a lookup that misses for some group (an absent $c), a binding that reads a row of the
// comprehension, and one that reads $group: each the walker's answer (whichever runs it)
fn test_a_lookup_after_the_group_by_that_misses_answers_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-post-miss-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, fapost_csv(20000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], p: [cast \$r.p :float], d: [cast \$r.d :float], f: \$r.f}]]]\n      [= \$half [?to-map [?for [in \$l \$li] [where [<= \$l.ok 2500]] [group-by \$l.ok] [yield (\$key, {k: \$key, h: true})]]]]\n"
	cases := {
		'miss':  '[?to-array [?for [in \$l \$li] [= \$q \$l.p] [group-by \$l.ok] [= \$c [\$map:get \$half \$key]]
				[order-by [\$sum \$group/q] desc] [limit 30] [yield {k: \$key, h: \$c.h, s: [\$sum \$group/q]}]]]'
		'row':   '[?to-array [?for [in \$l \$li] [= \$q \$l.p] [group-by \$l.ok] [= \$c [\$map:get \$half \$l.ok]]
				[order-by \$key] [limit 10] [yield {k: \$key, h: \$c.h}]]]'
		'group': '[?to-array [?for [in \$l \$li] [= \$q \$l.p] [group-by \$l.ok] [= \$c [\$map:get \$half [\$count \$group/q]]]
				[order-by \$key] [limit 10] [yield {k: \$key, h: \$c}]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fapost_eval(prog, true)
			fused := fapost_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		}
	}
}
