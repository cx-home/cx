module code

import os

// fused_agg_lookup_key_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a grouping whose
// key reads a lookup or a text slice, answered by the aggregate kernels (fused_agg.v) over the rows
// its [where]s keep, each as the walker answers it.
//
// TPC-H q08 groups by [$map:get $ordy $l.l_orderkey] (an order's year, a text), q09 by
// ([$map:get $supn $l.l_suppkey], [$map:get $oyear $l.l_orderkey]) (two texts), q16 by a record
// lookup's fields ($p.p_brand, $p.p_type, $p.p_size) with [$count [$distinct $group/s]], q22 by
// [$str:slice $c.c_phone 1 2]. A key part that read a lookup or a slice kept the grouping off the
// aggregate kernels (fl_binds_ext_only): each ran in the grouped pass's row kernels, the slowest
// cx pivots rows of box-1-pvpair8 (SF1 against pandas 3.0.6: q16 3.70x, q09 2.08x, q08 2.02x, q22 1.12x).

fn falk_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,qty,sk,cd,n,ph'
	mut x := u64(272281)
	for _ in 0 .. rows {
		mut r := []u64{len: 6}
		for j in 0 .. 6 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		cd := '199${r[3] % 7 + 2}-0${r[3] % 9 + 1}-1${r[3] % 10}'
		sb << '${r[0] % 3001 + 1},${r[1] % 50 + 1}.5,${r[2] % 40 + 1},${cd},${r[4] % 7},${r[5] % 30 + 10}-${r[5] % 977}'
	}
	return sb.join('\n') + '\n'
}

fn falk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn falk_check(cases map[string]string) {
	dir := os.join_path(os.temp_dir(), 'cx-fused-agg-lookup-key-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'l.csv')
	os.write_file(p, falk_csv(30000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/math' as=math]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$li [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], qty: [cast \$r.qty :float], sk: [cast \$r.sk :int], cd: \$r.cd, n: [cast \$r.n :int], ph: \$r.ph}]]]\n" +
		"      [= \$nm {0: \"FRANCE\", 1: \"GERMANY\", 2: \"FRANCE\", 3: \"PERU\", 4: \"CHINA\", 5: \"PERU\", 6: \"BRAZIL\"}]\n" +
		"      [= \$ym [?to-map [?for [in \$l \$li] [where [<= \$l.ok 2200]] [group-by \$l.ok] [yield (\$key, [\$string [+ 1992 [- \$key [* [\$math:floor-div \$key 7] 7]]]])]]]]\n" +
		"      [= \$pm [?to-map [?for [in \$l \$li] [where [<= \$l.sk 31]] [group-by \$l.sk] [yield (\$key, {b: [\$string [- \$key [* [\$math:floor-div \$key 5] 5]]], t: [?if [> \$key 15] [then \"ECONOMY\"] [else \"MEDIUM\"]], z: [\$math:floor-div \$key 4]})]]]]\n"
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in cases {
			prog := head + '  ' + q + ']'
			walk := falk_eval(prog, true)
			before := g_fused_agg_runs
			fused := falk_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fused_agg_runs > before, '${name} on ${workers}: the aggregate kernels did not answer the grouping'
		}
	}
}

fn test_a_key_of_a_text_lookup_runs_in_the_aggregate_kernels() {
	falk_check({
		// q08: one text lookup part (a year), the rows it misses dropped by a [where] first
		'q08-year': '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$ym \$l.ok]]] [where [> \$l.qty 20.0e0]]
			[= \$v [* \$l.qty 2.0e0]] [= \$br [?if [= [\$map:get \$nm \$l.n] "PERU"] [then \$v] [else 0.0e0]]]
			[group-by [\$map:get \$ym \$l.ok]] [order-by \$key]
			[yield {y: [cast \$key :int], share: [/ [\$sum \$group/br] [\$sum \$group/v]]}]]]'
		// q09: two text lookup parts (a nation that several keys share, a year)
		'q09-pair': '[?to-array [?for [in \$l \$li] [where [\$present [\$map:get \$ym \$l.ok]]] [where [< \$l.sk 9]]
			[= \$a [- [* \$l.qty 3.0e0] \$l.sk]]
			[group-by ([\$map:get \$nm \$l.n], [\$map:get \$ym \$l.ok])] [order-by [\$nth \$key 1] [\$nth \$key 2] desc]
			[yield {nation: [\$nth \$key 1], y: [cast [\$nth \$key 2] :int], profit: [\$sum \$group/a]}]]]'
	})
}

fn test_a_key_of_a_record_lookups_fields_runs_in_the_aggregate_kernels() {
	falk_check({
		// q16: a record lookup's text and int fields, distinct counts of another field
		'q16-parts': '[?to-array [?for [in \$x \$li] [where [\$present [\$map:get \$pm \$x.sk]]] [where [> \$x.qty 30.0e0]]
			[= \$p [\$map:get \$pm \$x.sk]] [= \$s \$x.ok]
			[group-by (\$p.b, \$p.t, \$p.z)]
			[= \$c [\$count [\$distinct \$group/s]]]
			[order-by \$c desc [\$nth \$key 1] [\$nth \$key 2] [\$nth \$key 3]]
			[yield {b: [\$nth \$key 1], t: [\$nth \$key 2], z: [\$nth \$key 3], cnt: \$c}]]]'
	})
}

fn test_a_key_of_a_text_slice_runs_in_the_aggregate_kernels() {
	falk_check({
		// q22: the first two characters of a text field, over a selective [where]
		'q22-codes': '[?to-array [?for [in \$c \$li] [where [> \$c.qty 40.0e0]] [= \$b \$c.qty]
			[group-by [\$str:slice \$c.ph 1 2]] [order-by \$key]
			[yield {code: \$key, n: \$count, tot: [\$sum \$group/b]}]]]'
	})
}
