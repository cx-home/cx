module code

import os

// fused_lazy_map_test.v — cx-core-code#272 (cx pivots TPC-H, cx interpreted): the map the fused map
// pass builds from a list's columns with an int key and a lookup table beside it (fm_lookup_of) is a
// LAZY map (cx-core-data map_lazy.v): no entry and no index is made until a read needs one, the
// later kernel reads the table, and every other read answers as the walker's map answers.
//
// TPC-H q12 and q09 at SF1 (box-1-pvpair11, core ced6b460): q12 1.43x and q09 1.42x pandas; the
// pass built three tables of 1.5 M order keys (the distinct check, the map's index, the lookup
// table) and 1.5 M 56 B entries no read of either query takes.
//
// The cases: q12's shape (a text field value read by a grouping through the table), q09's (a slice
// value as a grouping key part), then the same map read by the walker afterwards — its size, a
// lookup, its entries summed in order, its equality with a map the walker built, a put — and a
// duplicate key (the walker's CXERMAP-DUPKEY, never a lazy map).

fn flz_csv(rows int, dup bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'k,p,d,i'
	mut x := u64(272293)
	for i in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		k := if dup && i == rows - 7 { 1 } else { i * 2 + 1 }
		sb << '${k},${['1-URGENT', '2-HIGH', '3-MEDIUM', '4-NOT SPECIFIED', '5-LOW'][int(r % 5)]},199${r % 7}-0${r % 9 + 1}-1${r % 10},${r % 977}'
	}
	return sb.join('\n') + '\n'
}

fn flz_lines(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,q'
	mut x := u64(272294)
	for _ in 0 .. rows {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		sb << '${r % 24000 + 1},${r % 50}'
	}
	return sb.join('\n') + '\n'
}

fn flz_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn test_a_fused_int_keyed_map_with_a_table_is_lazy_and_reads_as_the_walkers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-lazy-map-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	po := os.join_path(dir, 'o.csv')
	pd := os.join_path(dir, 'd.csv')
	pl := os.join_path(dir, 'l.csv')
	os.write_file(po, flz_csv(12000, false)) or { panic(err) }
	os.write_file(pd, flz_csv(12000, true)) or { panic(err) }
	os.write_file(pl, flz_lines(40000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	head := "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$o0 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n      [= \$os [?for [in \$r \$o0] [yield {k: [cast \$r.k :int], p: \$r.p, d: \$r.d, i: [cast \$r.i :int]}]]]\n      [= \$d0 [\$csv:rows [\$io:open '${pd}' \"r\"]]]\n      [= \$ds [?for [in \$r \$d0] [yield {k: [cast \$r.k :int], p: \$r.p}]]]\n      [= \$l0 [\$csv:rows [\$io:open '${pl}' \"r\"]]]\n      [= \$li [?for [in \$r \$l0] [yield {ok: [cast \$r.ok :int], q: [cast \$r.q :int]}]]]\n"
	q12 := '[?to-array [?for [in \$l \$li] [where [< \$l.q 9]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$p [\$map:get \$m \$l.ok]]
				[= \$hi [?if [or [= \$p "1-URGENT"] [= \$p "2-HIGH"]] [then 1] [else 0]]] [= \$c \$l.q]
				[group-by \$l.q] [order-by \$key] [yield {q: \$key, hi: [\$sum \$group/hi], c: [\$sum \$group/c]}]]]'
	// each case: its program and the lazy maps the fused run makes (none for the duplicate key)
	cases := {
		// q12: a dictionary text value, read only through the table
		'text':      ['[= \$m [?for-map [in \$o \$os] [yield-map \$o.k \$o.p]]] ${q12}', '1']
		// q09: a slice value (a year), a key part of the grouping
		'slice':     ['[= \$m [?for-map [in \$o \$os] [yield-map \$o.k [\$str:slice \$o.d 1 4]]]]
			[?to-array [?for [in \$l \$li] [where [< \$l.q 20]] [where [\$present [\$map:get \$m \$l.ok]]] [= \$c \$l.q]
				[group-by [\$map:get \$m \$l.ok]] [order-by \$key] [yield {y: \$key, s: [\$sum \$group/c]}]]]',
			'1']
		// an int value over the rows a [where] keeps, then the walker's reads of the same map
		'read-back': ['[= \$m [?for-map [in \$o \$os] [where [< \$o.i 500]] [yield-map \$o.k \$o.i]]]
			[= \$w [?for-map [in \$o [?to-array [?for [in \$o \$os] [where [< \$o.i 500]] [yield \$o]]]] [yield-map \$o.k \$o.i]]]
			[= \$a ${q12}]
			(\$a, [\$count \$m], [\$map:get \$m 7], [\$map:get \$m 8], [?reduce [\$map:keys \$m] [using [?fn (\$s \$k) [+ [* \$s 3] \$k]]] [init 0]],
			 [\$sum [\$map:values \$m]], [= \$m \$w], [\$count [\$map:put \$m 2 5]], [\$map:get [\$map:put \$m 2 5] 2])',
			'1']
		// a key twice: the walker's refusal, never a lazy map
		'duplicate': ['[= \$m [?for-map [in \$o \$ds] [yield-map \$o.k \$o.p]]] ${q12}', '0']
	}
	for workers in [0, 4] {
		g_fused_workers = workers
		for name, c in cases {
			prog := head + '  ' + c[0] + ']'
			walk := flz_eval(prog, true)
			before := g_fm_lazy_maps
			fused := flz_eval(prog, false)
			if name != 'duplicate' {
				assert !walk.starts_with('ERR '), '${name}: ${walk}'
			} else {
				assert walk.contains('CXERMAP-DUPKEY'), '${name}: the walker did not refuse the key twice: ${walk.limit(160)}'
			}
			assert walk == fused, '${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_lazy_maps - before == c[1].u64(), '${name} on ${workers}: ${g_fm_lazy_maps - before} lazy maps made, want ${c[1]}'
		}
	}
}
