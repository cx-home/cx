module code

import os

// fused_map_par_test.v — cx-core-code#309 (cx pivots TPC-H q09, q12, q08, q05, q07, cx build
// --native): the lookup table a [?for-map] of an int key keeps beside its lazy map
// (fm_lookup_of) is made on the workers. The whole pass ran on the caller's thread — at SF1 on
// box-p (cell box-p-cea20, core 89f9c532, 1 ms samples) q09's caller was serial for 78 of its 85
// ms (fm_lookup_of 24, a year slice of every order 10, a lookup of every row 7), q12's for 30 of
// 34, q08's for 27 of 30 (the slice 15), q05's 20 of 36 and q07's 20 of 38 (a map whose values
// are lookups: 11 and 9). Now each worker reads a range of chunks — the kept rows' values (a
// column's cells or the kernel's vector: a slice, a lookup), the keys' least and greatest, a
// text value's index among the range's distinct texts — the caller joins the ranges' texts in
// range order (the first-seen order of the one walk), and the workers place their rows: a table
// by key (fused_map_dir_test.v) takes each row's cell from its own worker and the placed cells
// are counted against the rows (a key twice leaves one cell fewer: the walker's CXERMAP-DUPKEY);
// a hashed table is placed by the caller from the workers' values. The table is the one walk's,
// cell for cell. The answers stay the walker's bytes on 1 and 4 workers: int, text, float and
// kernel values (a lookup's, a slice's), every row and the rows a [where] keeps, close keys and
// keys far apart, a key the table does not hold, and a key twice in another range.

fn fmp_csv(rows int, dup bool) string {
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
		ok := if dup && i == rows - 7 { 1 } else { i * 4 + 1 } // the key twice: the first range's and the last's
		fk := int(r[0] % u64(rows + rows / 8)) * 4 + 1
		sb << '${ok},${fk},${r[1] % 7 + 10},${names[r[2] % 5]},199${r[3] % 7 + 2}-0${r[1] % 9 + 1}-1${r[2] % 9},${f64(r[3] % 100000) / 100.0:.2f}'
	}
	return sb.join('\n') + '\n'
}

fn fmp_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fmp_head(p string, key string, maps bool) string {
	m := if maps {
		'      [= \$mi [?for-map [in \$x \$o] [yield-map \$x.${key} \$x.t]]]\n' +
			'      [= \$mt [?for-map [in \$x \$o] [yield-map \$x.${key} \$x.nm]]]\n' +
			'      [= \$mf [?for-map [in \$x \$o] [where [< \$x.t 14]] [yield-map \$x.${key} \$x.p]]]\n' +
			'      [= \$my [?for-map [in \$x \$o] [yield-map \$x.${key} [\$str:slice \$x.d 1 4]]]]\n' +
			'      [= \$ml [?for-map [in \$x \$o] [where [> \$x.t 11]] [yield-map \$x.${key} [\$map:get \$mt \$x.${key}]]]]\n'
	} else {
		''
	}
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?lib 'cx-stdlib/strings' as=str]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], nk: [- [cast \$r.ok :int] 100000], fok: [cast \$r.fk :int], fwk: [* [cast \$r.fk :int] 1000000], fnk: [- [cast \$r.fk :int] 100000], t: [cast \$r.t :int], nm: \$r.nm, d: \$r.d, p: [cast \$r.p :float]}]]]\n" + m +
		'      [= \$all [?for-map [in \$x \$o] [yield-map \$x.${key} \$x.t]]]\n'
}

fn test_a_for_maps_table_is_made_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmp_csv(150000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	progs := {
		// q12: a text lookup under a comparison's [?if], summed
		'q12':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$mt \$c.fKEY]]] [= \$pr [\$map:get \$mt \$c.fKEY]] [= \$hi [?if [or [= \$pr "1-URGENT"] [= \$pr "2-HIGH"]] [then 1] [else 0]]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, hi: [\$sum \$group/hi], n: \$count}]]]'
		// q09: the key a slice's lookup and a lookup of a lookup, a float lookup summed
		'q09':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$mf \$c.fKEY]]] [where [\$present [\$map:get \$ml \$c.fKEY]]] [= \$a [* [\$map:get \$mf \$c.fKEY] \$c.p]] [group-by ([\$map:get \$ml \$c.fKEY], [\$map:get \$my \$c.fKEY])] [order-by \$key] [yield {a: [\$nth \$key 1], y: [\$nth \$key 2], s: [\$sum \$group/a], n: \$count}]]]'
		'int':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$mi \$c.fKEY]]] [= \$v [\$map:get \$mi \$c.fKEY]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]'
		'cmp':   '[?to-array [?for [in \$c \$o] [where [> [\$map:get \$mi \$c.KEY] 13]] [= \$q \$c.p] [group-by [\$map:get \$mt \$c.KEY]] [order-by \$key] [yield {nm: \$key, s: [\$sum \$group/q], n: \$count}]]]'
		// a key the table does not hold under a binding: the walker's absence
		'miss':  '[?to-array [?for [in \$c \$o] [= \$v [\$map:get \$mi \$c.fKEY]] [group-by \$c.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]]]'
		'get':   '[?to-array [?for [in \$k [-99999, -99995, 1, 2, 5, 9, 599997, 600001, 1000000, 5000000]] [yield [\$map:get \$mt \$k]]]]'
		'count': '[\$count \$mf]'
	}
	// ok: one key in four values (the table by key); wk: 4,000,000 apart (the hash)
	for key in ['ok', 'wk'] {
		head := fmp_head(p, key, true)
		for name, q in progs {
			prog := head + '  ' + q.replace('KEY', key) + ']'
			walk := fmp_eval(prog, true)
			if name != 'miss' {
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
			}
			for workers in [1, 4] {
				g_fused_workers = workers
				before := g_fm_par_maps
				fused := fmp_eval(prog, false)
				assert walk == fused, '${key} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				if workers == 1 {
					assert g_fm_par_maps == before, '${key} ${name}: one worker made a table by ranges'
				} else {
					// the five maps of the head (150,000 rows: three chunks, a range each)
					assert g_fm_par_maps >= before + 5, '${key} ${name} on ${workers}: ${g_fm_par_maps - before} of the head\'s five tables were made on the workers'
				}
			}
		}
	}
}

fn test_a_key_twice_in_two_ranges_is_the_walkers_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-par-dup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmp_csv(150000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for key in ['ok', 'wk'] {
		prog := fmp_head(p, key, false) + '  [\$count \$all]]'
		walk := fmp_eval(prog, true)
		assert walk.contains('CXERMAP-DUPKEY'), '${key}: the walker did not refuse the key: ${walk.limit(200)}'
		for workers in [1, 4] {
			g_fused_workers = workers
			before := g_fm_par_maps
			fused := fmp_eval(prog, false)
			assert walk == fused, '${key} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_par_maps == before, '${key} on ${workers}: a table was kept for a map the walker refuses'
		}
	}
}
