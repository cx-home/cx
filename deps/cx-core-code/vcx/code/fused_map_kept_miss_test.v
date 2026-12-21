module code

import os

// fused_map_kept_miss_test.v — cx-core-code#309 (cx pivots TPC-H q07 and q05, cx build --native):
// a [?for-map] whose value is a lookup and whose [where] keeps the rows the lookup holds — q07's
//
//   [= $ordn [?for-map [in $o $orders] [where [$present [$map:get $custn $o.o_custkey]]]
//              [yield-map $o.o_orderkey [$map:get $custn $o.o_custkey]]]]
//
// — keeps its lookup table and is a lazy map. fm_lookup_of read the value's vector for every row
// of a chunk and left the pass at the first row the lookup misses, kept or not: the rows the
// [where] drops are the ones that miss, so the map was made eagerly — one entry a kept row, the
// distinct check, the map's index, and the later kernel's table read back from the entries
// (q07 at SF1 on box-p, cell box-p-cea21, core 232877be, 1 ms samples: fm_entries 4, mk_map 2,
// fl_lookup_table 2, fm_keys_distinct 1 of the caller's 22 serial ms). Now only a KEPT row that
// misses leaves the pass (the walker's absent, its to answer). The answers stay the walker's
// bytes on 1 and 4 workers: a text and an int lookup under the [where] that keeps their rows, a
// tuple key, and a map with no [where] over rows that miss.

fn fmk_csv(rows int, dup bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,t,nm,d,p'
	mut x := u64(309026)
	names := ['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW']
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// ok: q12's order keys, one of each four values used
		ok := if dup && i == rows - 7 { 1 } else { i * 4 + 1 }
		fk := int(r[0] % u64(rows + rows / 8)) * 4 + 1
		sb << '${ok},${fk},${r[1] % 7 + 10},${names[r[2] % 5]},199${r[3] % 7 + 2}-0${r[1] % 9 + 1}-1${r[2] % 9},${f64(r[3] % 100000) / 100.0:.2f}'
	}
	return sb.join('\n') + '\n'
}

fn fmk_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}


fn fmk_head(p string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], fok: [cast \$r.fk :int], t: [cast \$r.t :int], nm: \$r.nm, p: [cast \$r.p :float]}]]]\n" +
		// the maps a third of the keys hold: a text and an int by key
		'      [= \$nat [?for-map [in \$x \$o] [where [< \$x.t 12]] [yield-map \$x.ok \$x.nm]]]\n' +
		'      [= \$num [?for-map [in \$x \$o] [where [< \$x.t 12]] [yield-map \$x.ok \$x.t]]]\n'
}

fn test_a_lookup_valued_for_map_under_the_where_that_keeps_its_rows_is_a_lazy_map() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-kept-miss-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmk_csv(150000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fmk_head(p)
	// the map under test, then a read of it; `lazy`: the maps the pass answers lazily ($nat, $num
	// and the map under test)
	cases := {
		// q07: a text lookup, the rows the lookup holds
		'text':  '[= \$m [?for-map [in \$x \$o] [where [\$present [\$map:get \$nat \$x.fok]]] [yield-map \$x.ok [\$map:get \$nat \$x.fok]]]]\n  [?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$m \$c.fok]]] [= \$q \$c.p] [group-by [\$map:get \$m \$c.fok]] [order-by \$key] [yield {nm: \$key, s: [\$sum \$group/q], n: \$count}]]]'
		// q05: an int lookup
		'int':   '[= \$m [?for-map [in \$x \$o] [where [\$present [\$map:get \$num \$x.fok]]] [yield-map \$x.ok [\$map:get \$num \$x.fok]]]]\n  [?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$m \$c.fok]]] [= \$q \$c.p] [group-by [\$map:get \$m \$c.fok]] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/q], n: \$count}]]]'
		'count': '[= \$m [?for-map [in \$x \$o] [where [\$present [\$map:get \$nat \$x.fok]]] [yield-map \$x.ok [\$map:get \$nat \$x.fok]]]]\n  [\$count \$m]'
	}
	for name, q in cases {
		prog := head + '      ' + q + ']'
		walk := fmk_eval(prog, true)
		assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${name}: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fm_lazy_maps
			fused := fmk_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_lazy_maps >= before + 3, '${name} on ${workers}: ${g_fm_lazy_maps - before} lazy maps of 3 — the map whose [where] keeps the rows its lookup holds was made eagerly'
		}
	}
}

fn test_a_kept_row_that_misses_is_the_walkers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-kept-miss-w-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmk_csv(150000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := fmk_head(p)
	cases := {
		// no [where]: most rows miss
		'all':   '[= \$m [?for-map [in \$x \$o] [yield-map \$x.ok [\$map:get \$nat \$x.fok]]]]\n  [\$count \$m]'
		// a [where] that keeps rows the lookup does not hold
		'other': '[= \$m [?for-map [in \$x \$o] [where [> \$x.t 13]] [yield-map \$x.ok [\$map:get \$num \$x.fok]]]]\n  [\$count \$m]'
	}
	for name, q in cases {
		prog := head + '      ' + q + ']'
		walk := fmk_eval(prog, true)
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fm_lazy_maps
			fused := fmk_eval(prog, false)
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_lazy_maps <= before + 2, '${name} on ${workers}: a map with a kept row its lookup misses was answered lazily'
		}
	}
}
