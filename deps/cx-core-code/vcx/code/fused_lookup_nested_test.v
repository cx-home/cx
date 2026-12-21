module code

import os

// fused_lookup_nested_test.v — cx-core-code#309 (cx pivots TPC-H q05, cx build --native): a grouped
// pass whose key is a lookup of a lookup,
//
//   [?for [in $l $li] [where [$present [$map:get $ordn $l.l_orderkey]]] [where [$present [$map:get $supn $l.l_suppkey]]] …
//     [group-by [$map:get $nat [$map:get $supn $l.l_suppkey]]] …]
//
// read both lookups for EVERY row of a chunk — the inner one a miss for most rows, so the outer
// went a row at a time through the general probe — where the [where]s before it keep fewer than
// one row in a hundred: at SF1 on box-p (cell box-p-cea28, core b5fa5153, 1 ms samples) 56 of q05's
// scan workers' 124 ms (fl_lookup_direct 19, fl_lookup_vec 16, its stores and copies 21). When
// the kept rows are at most one in fl_kept_ratio, both are read for the kept rows alone
// (fl_lookup_nested_kept, g_fl_nested_kept): the inner lookup's values at those rows, then the
// outer's probe of them a block at a time. The answers stay the walker's bytes on 1 and 4
// workers: q05's form, an int value as the key (its kept rows gathered for the aggregate
// kernels), a nested lookup summed, a default, a kept row whose inner or outer lookup misses (the
// walker's to answer), most rows kept.

fn fln_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'id,sk,ok2,t,nk,st,nm,p,disc'
	mut x := u64(309048)
	names := ['CHINA', 'INDIA', 'JAPAN', 'VIETNAM', 'INDONESIA']
	for i in 0 .. rows {
		mut r := []u64{len: 5}
		for j in 0 .. 5 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		st := if r[1] % 2 == 0 { 'F' } else { 'O' }
		sb << '${i + 1},${r[0] % 1000 + 1},${r[2] % u64(rows) + 1},${r[3] % 7 + 10},${r[4] % 25 + 1},${st},${names[r[4] % 5]},${f64(r[2] % 1000000) / 100.0:.2f},0.0${r[0] % 10}'
	}
	return sb.join('\n') + '\n'
}

fn fln_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// $nat: nation key -> name (every key 1 .. 25), $nat20: the keys 1 .. 20 only, $natk: nation key
// -> an int; $supn: supplier -> its nation key (two suppliers in seven); $ordn: order -> a nation
// key (one order in fourteen)
fn fln_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {id: [cast \$r.id :int], sk: [cast \$r.sk :int], ok2: [cast \$r.ok2 :int], t: [cast \$r.t :int], nk: [cast \$r.nk :int], st: \$r.st, nm: \$r.nm, p: [cast \$r.p :float], disc: [cast \$r.disc :float]}]]]\n" +
		'      [= \$nat [?for-map [in \$x \$o] [where [<= \$x.id 25]] [yield-map \$x.id \$x.nm]]]\n' +
		'      [= \$nat20 [?for-map [in \$x \$o] [where [<= \$x.id 20]] [yield-map \$x.id \$x.nm]]]\n' +
		'      [= \$natk [?for-map [in \$x \$o] [where [<= \$x.id 25]] [yield-map \$x.id \$x.t]]]\n' +
		'      [= \$supn [?for-map [in \$x \$o] [where [<= \$x.id 1000]] [where [< \$x.t 12]] [yield-map \$x.id \$x.nk]]]\n' +
		'      [= \$ordn [?for-map [in \$x \$o] [where [= \$x.st "F"]] [where [< \$x.t 11]] [yield-map \$x.id \$x.nk]]]\n'
}

fn test_a_lookup_of_a_lookup_is_read_for_the_kept_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lookup-nested-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fl_nested_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fln_csv(200000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fln_head(p)
	both := '[where [\$present [\$map:get \$ordn \$c.ok2]]] [where [\$present [\$map:get \$supn \$c.sk]]]'
	// [0] the program; [1] 'kept': the nested lookup is read for the kept rows alone, 'whole': for
	// every row, as before
	progs := {
		// q05: two probes, the two lookups compared, the key a text lookup of an int lookup, a float sum
		'q05':   ['[?to-array [?for [in \$c \$o] ${both} [where [= [\$map:get \$supn \$c.sk] [\$map:get \$ordn \$c.ok2]]] [= \$rev [* \$c.p [- 1 \$c.disc]]] [group-by [\$map:get \$nat [\$map:get \$supn \$c.sk]]] [= \$revenue [\$sum \$group/rev]] [order-by \$revenue desc] [yield {n: \$key, revenue: \$revenue}]]]', 'kept']
		// the key an int lookup of an int lookup, the yield the aggregate kernels': its kept rows
		// gathered first and the key read over them alone (fl_agg_filtered, fl_key_calc —
		// cx-core-code#272), so the grouped pass never reads it
		'int':   ['[?to-array [?for [in \$c \$o] ${both} [group-by [\$map:get \$natk [\$map:get \$supn \$c.sk]]] [order-by \$key] [yield {k: \$key, n: \$count}]]]', 'gathered']
		// a nested lookup summed, the key a field
		'sum':   ['[?to-array [?for [in \$c \$o] ${both} [= \$v [\$map:get \$natk [\$map:get \$ordn \$c.ok2]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]', '']
		// a default for a key the outer table does not hold
		'else':  ['[?to-array [?for [in \$c \$o] ${both} [= \$v [?else [\$map:get \$natk [\$map:get \$supn \$c.sk]] 0]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]', '']
		// kept rows whose inner lookup misses, and whose outer does: the walker's answer
		'inner': ['[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$ordn \$c.ok2]]] [group-by [\$map:get \$nat [\$map:get \$supn \$c.sk]]] [order-by \$count desc] [yield {n: \$key, c: \$count}]]]', '']
		'outer': ['[?to-array [?for [in \$c \$o] ${both} [group-by [\$map:get \$nat20 [\$map:get \$supn \$c.sk]]] [order-by \$count desc] [yield {n: \$key, c: \$count}]]]', '']
		// most rows kept: every row read
		'wide':  ['[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$supn \$c.sk]]] [where [>= \$c.t 10]] [group-by [\$map:get \$nat [\$map:get \$supn \$c.sk]]] [order-by \$key] [yield {n: \$key, c: \$count}]]]', 'whole']
	}
	for name, q in progs {
		prog := head + '  ' + q[0] + ']'
		walk := fln_eval(prog, true)
		if name !in ['inner', 'outer'] {
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		}
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fl_nested_kept
			agg := g_fused_agg_runs
			fused := fln_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			if q[1] == 'kept' {
				assert g_fl_nested_kept > before, '${name} on ${workers}: the nested lookup was read for every row (aggregate kernels +${g_fused_agg_runs - agg})'
			} else if q[1] == 'gathered' {
				assert g_fused_agg_runs > agg && g_fl_nested_kept == before, '${name} on ${workers}: the kept rows were not gathered for the aggregate kernels (aggregate kernels +${g_fused_agg_runs - agg}, nested kept +${g_fl_nested_kept - before})'
			} else if q[1] == 'whole' {
				assert g_fl_nested_kept == before, '${name} on ${workers}: a pass that keeps most rows read the kept rows alone'
			}
		}
		// the switch: every row's, the same bytes
		g_fl_nested_off = true
		g_fused_workers = 4
		before := g_fl_nested_kept
		fused := fln_eval(prog, false)
		g_fl_nested_off = false
		assert walk == fused, '${name} off: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		assert g_fl_nested_kept == before, '${name} off: the nested lookup was read for the kept rows alone'
	}
}
