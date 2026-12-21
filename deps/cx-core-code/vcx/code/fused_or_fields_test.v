module code

import os

// fused_or_fields_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): a selection's
// [where] that is an [or] of conjunctions over several fields,
//
//   [?for-map [in $p $part]
//     [where [or [and [= $p.p_brand "Brand#12"] [$present [$map:get $sm $p.p_container]] [>= $p.p_size 1] [<= $p.p_size 5]]
//                [and [= $p.p_brand "Brand#23"] [$present [$map:get $md $p.p_container]] [>= $p.p_size 1] [<= $p.p_size 10]] …]]
//     [yield-map $p.p_partkey $p.p_brand]]
//
// (TPC-H q19's part bands as the colbars kit writes them) runs on the columns — each conjunction's
// [where]s by the fields' kernels, a row any conjunction keeps kept — in the lookup map and the
// selection, and answers the walker's bytes on 0 and 4 workers. Before the fix the [where] was no
// selection's (one field per tree) and q19 refused at 38:16 under CX_STRICT_FALLBACK=1.

fn fof_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_an_or_of_conjunctions_over_several_fields_runs_on_the_columns_as_the_walker() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-or-fields-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	mut sb := []string{cap: 30001}
	sb << 'pk,brand,cont,size,price'
	conts := ['SM CASE', 'SM BOX', 'MED BAG', 'MED PKG', 'LG CASE', 'LG PACK', 'JUMBO JAR', 'WRAP DRUM']
	mut x := u64(272319)
	for i in 0 .. 30000 {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		sb << '${i + 1},Brand#${r[0] % 5 + 1}${r[1] % 5 + 1},${conts[r[2] % 8]},${r[3] % 50 + 1},${f64(r[1] % 1000000) / 100.0:.2f}'
	}
	p := os.join_path(dir, 'part.csv')
	os.write_file(p, sb.join('\n') + '\n') or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$part [?for [in \$r \$r0] [yield {p_partkey: [cast \$r.pk :int], p_brand: \$r.brand, p_container: \$r.cont, p_size: [cast \$r.size :int], price: [cast \$r.price :float]}]]]\n      [= \$sm {'SM CASE': true, 'SM BOX': true}]\n      [= \$md {'MED BAG': true, 'MED PKG': true}]\n      [= \$lg {'LG CASE': true, 'LG PACK': true}]\n"
	band := '[or [and [= \$p.p_brand "Brand#12"] [\$present [\$map:get \$sm \$p.p_container]] [>= \$p.p_size 1] [<= \$p.p_size 5]] [and [= \$p.p_brand "Brand#23"] [\$present [\$map:get \$md \$p.p_container]] [>= \$p.p_size 1] [<= \$p.p_size 10]] [and [= \$p.p_brand "Brand#34"] [\$present [\$map:get \$lg \$p.p_container]] [>= \$p.p_size 1] [<= \$p.p_size 15]]]'
	maps := {
		'q19-band':  '[\$count [\$map:keys [?for-map [in \$p \$part] [where ${band}] [yield-map \$p.p_partkey \$p.p_brand]]]]'
		'band-vals': '[\$str:join [\$map:values [?for-map [in \$p \$part] [where ${band}] [yield-map \$p.p_partkey \$p.p_brand]]] ","]'
		'or-then':   '[\$count [\$map:keys [?for-map [in \$p \$part] [where [< \$p.price 9000.0e0]] [where [or [= \$p.p_size 7] [\$str:starts-with \$p.p_container "JUMBO"]]] [yield-map \$p.p_partkey true]]]]'
	}
	sels := {
		'sel-band': '[?to-array [?for [in \$p \$part] [where ${band}] [yield \$p]]]'
		'sel-not':  '[?to-array [?for [in \$p \$part] [where [or [and [= \$p.p_brand "Brand#11"] [not [\$present [\$map:get \$sm \$p.p_container]]]] [> \$p.price 9990.0e0]]] [yield \$p.p_partkey]]]'
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, q in maps {
			prog := head + '  ' + q + ']'
			walk := fof_eval(prog, true)
			fused := fof_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the kernel\'s answer ${fused} differs from the walker\'s ${walk}'
		}
		for name, q in sels {
			prog := head + '  ' + q + ']'
			walk := fof_eval(prog, true)
			before := g_fused_select_runs
			fused := fof_eval(prog, false)
			assert !walk.starts_with('ERR '), '${name}: ${walk}'
			assert walk == fused, '${name} on ${workers}: the answers differ'
			assert g_fused_select_runs > before, '${name} on ${workers}: no fused pass ran (the [or] over several fields walked)'
		}
	}
}
