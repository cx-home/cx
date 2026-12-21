module code

import os

// fused_map_kept_vals_test.v — cx-core-code#309 piece 131 (map_kept_vals): a [?for-map]'s value
// lookup made by chunk ranges reads the kept rows' keys only.
//
// fm_par_vals (fused_map_par.v) reads a [?for-map]'s value kernel — a lookup [$map:get M K] or a
// text slice — with fl_vec over every row of each chunk, then takes the kept rows' cells. TPC-H
// q07's $ordn keeps the orders whose customer is French or German (2 nations of 25: 8 % of 1.5 M)
// and probes $custn for all 1.5 M: box-1 arm64, cx build --native of cx-core-code
// column-engine-a/one-ptr-r56b 21f43b6b, q07's window x20 under sample
// (STREAMS/state/measure/bin/column-engine-a/prof-cea70/q07.s1.sample.txt): fl_lookup_lane 197
// worker samples, 190 of them under fm_par_vals > fl_vec > fl_lookup_direct.
//
// Now a range whose kept rows are at most one in fl_kept_ratio of a chunk reads the kernel for those
// rows alone (fl_vec_kept, the grouped scan's reader): the same cells at the same rows, so the table
// is the one walk's cell for cell; a kept row the lookup misses still leaves the pass.

fn fkv_csv(dir string) (string, string) {
	nats := ['ALGERIA', 'ARGENTINA', 'BRAZIL', 'CANADA', 'EGYPT', 'ETHIOPIA', 'FRANCE', 'GERMANY',
		'INDIA', 'INDONESIA', 'IRAN', 'IRAQ', 'JAPAN', 'JORDAN', 'KENYA', 'MOROCCO', 'MOZAMBIQUE',
		'PERU', 'CHINA', 'ROMANIA', 'SAUDI ARABIA', 'VIETNAM', 'RUSSIA', 'UNITED KINGDOM',
		'UNITED STATES']
	mut cb := []string{cap: 20001}
	cb << 'ck,nat,bal'
	mut x := u64(309128)
	for i in 0 .. 20000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		cb << '${i + 1},${nats[r % 25]},${f64(r % 1000000) / 100.0:.2f}'
	}
	mut ob := []string{cap: 400001}
	ob << 'ok,ck,t,p'
	for i in 0 .. 400000 {
		x = x * 6364136223846793005 + 1442695040888963407
		r := x >> 33
		ob << '${i * 4 + 1},${r % 20000 + 1},${(r >> 20) % 7 + 10},${f64((r >> 3) % 100000) / 100.0:.2f}'
	}
	pc := os.join_path(dir, 'c.csv')
	po := os.join_path(dir, 'o.csv')
	os.write_file(pc, cb.join('\n') + '\n') or { panic(err) }
	os.write_file(po, ob.join('\n') + '\n') or { panic(err) }
	return pc, po
}

fn fkv_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fkv_head(pc string, po string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n" +
		"[?let [= \$c0 [\$csv:rows [\$io:open '${pc}' \"r\"]]]\n" +
		'      [= \$cu [?for [in \$r \$c0] [yield {ck: [cast \$r.ck :int], nat: \$r.nat, bal: [cast \$r.bal :float]}]]]\n' +
		"      [= \$o0 [\$csv:rows [\$io:open '${po}' \"r\"]]]\n" +
		'      [= \$o [?for [in \$r \$o0] [yield {ok: [cast \$r.ok :int], ck: [cast \$r.ck :int], t: [cast \$r.t :int], p: [cast \$r.p :float]}]]]\n' +
		'      [= \$cn [?for-map [in \$c \$cu] [where [or [= \$c.nat "FRANCE"] [= \$c.nat "GERMANY"]]] [yield-map \$c.ck \$c.nat]]]\n' +
		'      [= \$ci [?for-map [in \$c \$cu] [where [or [= \$c.nat "FRANCE"] [= \$c.nat "GERMANY"]]] [yield-map \$c.ck [* \$c.ck 3]]]]\n' +
		'      [= \$cf [?for-map [in \$c \$cu] [where [or [= \$c.nat "FRANCE"] [= \$c.nat "GERMANY"]]] [yield-map \$c.ck \$c.bal]]]\n'
}

fn test_a_for_maps_value_lookup_reads_the_kept_rows_only() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-kept-vals-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_kept_vals_off = false
	}
	pc, po := fkv_csv(dir)
	caps_set_all()
	effects_trace_disable()
	// q07's $ordn: the orders a present lookup keeps (8 %), each with the lookup's value
	maps := {
		'text': '[= \$om [?for-map [in \$x \$o] [where [\$present [\$map:get \$cn \$x.ck]]] [yield-map \$x.ok [\$map:get \$cn \$x.ck]]]]'
		'int':  '[= \$om [?for-map [in \$x \$o] [where [\$present [\$map:get \$ci \$x.ck]]] [yield-map \$x.ok [\$map:get \$ci \$x.ck]]]]'
		'flt':  '[= \$om [?for-map [in \$x \$o] [where [\$present [\$map:get \$cf \$x.ck]]] [yield-map \$x.ok [\$map:get \$cf \$x.ck]]]]'
	}
	sum := {
		'text': '[= \$fr [?if [= \$v "FRANCE"] [then 1] [else 0]]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, fr: [\$sum \$group/fr], n: \$count}]'
		'int':  '[group-by \$x.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/v], n: \$count}]'
		'flt':  '[= \$a [* \$v \$x.p]] [group-by \$x.t] [order-by \$key] [yield {t: \$key, s: [\$sum \$group/a], n: \$count}]'
	}
	mut kept := u64(0)
	for mname, m in maps {
		reads := {
			'group': '[?to-array [?for [in \$x \$o] [where [\$present [\$map:get \$om \$x.ok]]] [= \$v [\$map:get \$om \$x.ok]] ' + sum[mname] + ']]'
			'get':   '[?to-array [?for [in \$k [-3, 1, 5, 9, 13, 801, 1599997, 1599999, 9000001]] [yield [\$map:get \$om \$k]]]]'
		}
		for rname, rd in reads {
			prog := fkv_head(pc, po) + '      ' + m + '\n  ' + rd + ']'
			walk := fkv_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${mname} ${rname}: ${walk.limit(200)}'
			for workers in [2, 4, 7] {
				g_fused_workers = workers
				before := g_fm_kept_vals
				pm := g_fm_par_maps
				fused := fkv_eval(prog, false)
				assert walk == fused, '${mname} ${rname} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fm_par_maps > pm, '${mname} ${rname} on ${workers}: \$om was not made by ranges'
				got := g_fm_kept_vals - before
				assert got > 0, '${mname} ${rname} on ${workers}: no range read \$om\'s value lookup for its kept rows only'
				kept += got
				// the switch: every row's lookup, as before — the same answer
				g_fm_kept_vals_off = true
				b2 := g_fm_kept_vals
				off := fkv_eval(prog, false)
				g_fm_kept_vals_off = false
				assert off == fused, '${mname} ${rname} on ${workers}: the answers differ with the switch'
				assert g_fm_kept_vals == b2, '${mname} ${rname} on ${workers}: the switch did not hold'
			}
		}
	}
	assert kept > 0
}

fn test_a_kept_row_the_value_lookup_misses_is_still_the_walkers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-kept-miss-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_kept_vals_off = false
	}
	pc, po := fkv_csv(dir)
	caps_set_all()
	effects_trace_disable()
	// the [where] keeps rows by another field (one in seven), most of whose keys $cn does not hold
	prog := fkv_head(pc, po) +
		'      [= \$om [?for-map [in \$x \$o] [where [= \$x.t 12]] [yield-map \$x.ok [\$map:get \$cn \$x.ck]]]]\n' +
		'  [?to-array [?for [in \$k [1, 5, 9, 13, 17, 21, 25]] [yield [\$present [\$map:get \$om \$k]]]]]]'
	walk := fkv_eval(prog, true)
	for workers in [2, 4] {
		g_fused_workers = workers
		fused := fkv_eval(prog, false)
		assert walk == fused, 'on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
		g_fm_kept_vals_off = true
		off := fkv_eval(prog, false)
		g_fm_kept_vals_off = false
		assert off == fused, 'on ${workers}: the answers differ with the switch'
	}
}
