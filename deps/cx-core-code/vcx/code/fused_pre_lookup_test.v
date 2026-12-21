module code

import os

// fused_pre_lookup_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a lookup map the
// fused map pass builds from a list's columns ([?for-map … [yield-map $o.k $o.v]]) is read by a later
// kernel through the table the pass made of it from the columns (fm_lookup_of, fl_pre_find), not
// one read back from the map's entries — each answer as the walker's.
//
// TPC-H q12 reads [$map:get $prio $l.l_orderkey] of a 150 000-entry map at SF0.1: reading its table
// back from the entries took 3.2 of the grouping's 5.1 ms (q12 1.56x pandas at SF1 on box-1).
// The cases: a dictionary text value (q12's priorities), an int value, a float value, a slice
// value (q09's years), and the same int map read under [?else LOOKUP 0] and then plainly (the
// default is the [?else]'s read only, never the shared table's).

fn fpl_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,p,d,x,i'
	mut x := u64(272290)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${i * 2 + 1},${['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW'][int(r % 5)]},199${r % 7}-0${r % 9 + 1}-1${r % 10},${r % 1000}.25,${r % 977}'
	}
	return sb.join('\n') + '\n'
}

fn fpl_lines(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,q'
	mut x := u64(272291)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 24000 + 1},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn fpl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_lookup_of_a_fused_map_reads_the_table_made_from_its_columns() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-pre-lookup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	po := os.join_path(dir, 'o.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(po, fpl_csv(12000)) or { panic(err) }
	os.write_file(pl, fpl_lines(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$o0 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n      [= \$os [?for [in \$r \$o0] [yield {k: [cast \$r.k :int], p: \$r.p, d: \$r.d, x: [cast \$r.x :float], i: [cast \$r.i :int]}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$li [?for [in \$r \$l0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :int]}]]]\n"
	cases := {
		// q12: a dictionary text value, read for a conditional over the rows a [where] keeps
		'text': '[= \$m [?for-map [in \$o \$os] [yield-map \$o.k \$o.p]]]
			[?to-array [?for [in \$l \$li] [where [< \$l.q 9]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$p [\$map:get \$m \$l.ok]]
				[= \$hi [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]] [= \$c \$l.q]
				[group-by \$l.q] [order-by \$key] [yield {q: \$key, hi: [\$sum \$group/hi], c: [\$sum \$group/c]}]]]'
		// an int value, summed
		'int': '[= \$m [?for-map [in \$o \$os] [where [< \$o.k 20001]] [yield-map \$o.k \$o.i]]]
			[?to-array [?for [in \$l \$li] [where [< \$l.q 9]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$v [\$map:get \$m \$l.ok]]
				[group-by \$l.q] [order-by \$key] [yield {q: \$key, s: [\$sum \$group/v]}]]]'
		// a float value, summed
		'float': '[= \$m [?for-map [in \$o \$os] [yield-map \$o.k \$o.x]]]
			[?to-array [?for [in \$l \$li] [where [< \$l.q 9]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$v [\$map:get \$m \$l.ok]]
				[group-by \$l.q] [order-by \$key] [yield {q: \$key, s: [\$sum \$group/v]}]]]'
		// q09: a slice value (a year), a key part of the grouping
		'slice': '[= \$m [?for-map [in \$o \$os] [yield-map \$o.k [\$str:slice \$o.d 1 4]]]]
			[?to-array [?for [in \$l \$li] [where [< \$l.q 20]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$c \$l.q]
				[group-by [\$map:get \$m \$l.ok]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/c]}]]]'
		// the same int map under [?else LOOKUP 0], then read plainly: a miss is the walker's absent
		'else': '[= \$m [?for-map [in \$o \$os] [where [< \$o.k 9001]] [yield-map \$o.k \$o.i]]]
			[= \$a [?to-array [?for [in \$l \$li] [where [< \$l.q 9]] [= \$v [?else [\$map:get \$m \$l.ok] 0]] [group-by \$l.q] [order-by \$key] [yield {q: \$key, s: [\$sum \$group/v]}]]]]
			[= \$b [?to-array [?for [in \$l \$li] [where [< \$l.q 9]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$v [\$map:get \$m \$l.ok]] [group-by \$l.q] [order-by \$key] [yield {q: \$key, s: [\$sum \$group/v]}]]]]
			(\$a, \$b)'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := fpl_eval(prog, true)
			before := g_fl_pre_hits
			fused := fpl_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fl_pre_hits > before, '${name} on ${workers}: no lookup read the table the map pass made'
		}
	}
}
