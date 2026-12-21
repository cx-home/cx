module code

import os

// fused_map_pres_test.v — cx-core-code#309 (cx pivots TPC-H q21, cx build --native): a [?for-map]
// over a record list whose key is an int field and whose value is the literal `true` is a LAZY map
// with a presence table beside it (fm_pres_of, fl_pre_put): a later kernel's [$present [$map:get M
// K]] reads the table, and no entry, node or index is made until a read needs one. Any other read
// of the map (its value through [$map:get], the map itself) answers what the eager map answers,
// and a key two kept rows hold is the walker's to refuse (CXERMAP-DUPKEY).
//
// TPC-H q21 at SF1 on box-p (cell box-p-cea19, core 56f03b2b, 1 ms samples): its
//
//   [= $final [?for-map [in $o $orders] [where [= $o.o_orderstatus "F"]] [yield-map $o.o_orderkey true]]]
//
// checked 729,000 keys distinct in a hash (fm_keys_distinct 6 ms), made their entries (fm_entries
// 5) and the map's index (cx__mk_map_node 10) on the caller's thread, and $ans's [where [$present
// [$map:get $final $l.l_orderkey]]] read those entries into a probe (sp_probe_of 10): 31 of the
// caller's 91 serial ms of 188.

fn fmpres_csv(rows int, dup bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,ck,p,t,st'
	mut x := u64(309021)
	for i in 0 .. rows {
		mut r := []u64{len: 3}
		for j in 0 .. 3 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// ok: q21's order keys, four of each 32 values used (the head's wk: the same keys 1,000,000 apart)
		ok := if dup && i == rows - 7 { 1 } else { (i / 4) * 32 + i % 4 + 1 }
		st := if r[0] % 2 == 0 { 'F' } else { 'O' }
		sb << '${ok},${r[0] % 30000 * 8 + 1},${r[1] % 9000 + 100},${r[2] % 7 + 10},${st}'
	}
	return sb.join('\n') + '\n'
}

fn fmpres_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fmpres_head(p string, key string, kept bool) string {
	f := if kept { '      [= \$f [?for-map [in \$x \$o] [where [= \$x.st "F"]] [yield-map \$x.${key} true]]]\n' } else { '' }
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], ck: [cast \$r.ck :int], p: [cast \$r.p :int], t: [cast \$r.t :int], st: \$r.st}]]]\n" + f + "      [= \$all [?for-map [in \$x \$o] [yield-map \$x.${key} true]]]\n"
}

fn test_a_for_map_of_an_int_key_to_true_is_a_presence_table() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-pres-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmpres_csv(60000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	grp := '[= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
	// the probes a kernel answers from the presence table (g_fl_pre_hits)
	probe := {
		// q21's $ans: the lines of finished orders (here: rows by another key column), grouped
		'q21-ans': '[?to-array [?for [in \$c \$o] [where [> \$c.p 4000]] [where [\$present [\$map:get \$f \$c.ck]]] ${grp}'
		'not':     '[?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$f \$c.ck]]]] ${grp}'
		'own':     '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$f \$c.KEY]]] ${grp}'
		'every':   '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$all \$c.ck]]] ${grp}'
	}
	// other reads of the map: the eager map's answers
	other := {
		'count': '[\$count \$f]'
		'get':   '[?to-array [?for [in \$k [1, 2, 3, 4, 5, 33, 34, 9000, 479969, 479972, 479973]] [yield [\$map:get \$f \$k]]]]'
		'value': '[?to-array [?for [in \$c \$o] [where [= [\$map:get \$f \$c.ck] true]] ${grp}'
		'keys':  '[?to-array [?for [in \$k [\$map:keys \$f]] [where [< \$k 200]] [yield \$k]]]'
	}
	// ok: keys close together (a table of one state a key value); wk: keys 32,000,000 apart (a hash)
	for key in ['ok', 'wk'] {
		head := fmpres_head(p, key, true)
		for workers in [0, 1, 4] {
			g_fused_workers = workers
			for name, q in probe {
				prog := head + '  ' + q.replace('KEY', key) + ']'
				walk := fmpres_eval(prog, true)
				before := g_fm_pres_maps
				hits := g_fl_pre_hits
				fused := fmpres_eval(prog, false)
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
				assert walk == fused, '${key} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fm_pres_maps > before, '${key} ${name} on ${workers}: the [?for-map] was not a presence table'
				assert g_fl_pre_hits > hits, '${key} ${name} on ${workers}: the [\$present] probe did not read the presence table'
			}
			for name, q in other {
				prog := head + '  ' + q.replace('KEY', key) + ']'
				walk := fmpres_eval(prog, true)
				fused := fmpres_eval(prog, false)
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
				assert walk == fused, '${key} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			}
		}
	}
}

fn test_a_key_two_kept_rows_hold_is_the_walkers_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-pres-dup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmpres_csv(60000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for key in ['ok', 'wk'] {
		for workers in [0, 4] {
			g_fused_workers = workers
			prog := fmpres_head(p, key, false) + '  [\$count \$all]]'
			walk := fmpres_eval(prog, true)
			before := g_fm_pres_maps
			fused := fmpres_eval(prog, false)
			assert walk.contains('CXERMAP-DUPKEY'), '${key}: the walker did not refuse the key: ${walk.limit(200)}'
			assert walk == fused, '${key} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_pres_maps == before, '${key} on ${workers}: a presence table was kept for a map the walker refuses'
		}
	}
}

// Piece 80 (pres_par): the kept rows' keys of a presence table are read on the workers, a range of
// the kept rows each with its own least and greatest key; the table is then filled on the caller's
// thread as before (a key two kept rows hold: the walker's refusal). q21's $final read its 729,000
// keys a row at a time on the caller's thread (fm_pres_of: 13 of the caller's samples in ten
// queries, q21's query window, cell box-p-cea34, cx build --native, box-p arm64). The probes answer
// the walker's bytes on 1, 4 and 5 workers with the keys read on the workers and on the caller
// (g_fm_pres_par_off), counted (g_fm_pres_par); a key twice is still refused.
fn test_a_presence_tables_keys_are_read_on_the_workers() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-pres-par-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_pres_par_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmpres_csv(150000, false)) or { panic(err) }
	pd := os.join_path(dir, 'od.csv')
	os.write_file(pd, fmpres_csv(150000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	grp := '[= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
	for key in ['ok', 'wk'] {
		progs := [
			fmpres_head(p, key, true) + '  [?to-array [?for [in \$c \$o] [where [> \$c.p 4000]] [where [\$present [\$map:get \$f \$c.ck]]] ${grp}]',
			fmpres_head(p, key, true) + '  [?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$all \$c.ck]]] ${grp}]',
		]
		for pi, prog in progs {
			walk := fmpres_eval(prog, true)
			assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${pi}: ${walk.limit(200)}'
			for off in [false, true] {
				g_fm_pres_par_off = off
				for workers in [1, 4, 5] {
					g_fused_workers = workers
					par0 := g_fm_pres_par
					fused := fmpres_eval(prog, false)
					assert walk == fused, '${key} ${pi} on ${workers} off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
					if off || workers == 1 {
						assert g_fm_pres_par == par0, '${key} ${pi} on ${workers} off ${off}: the keys were read on the workers'
					} else {
						assert g_fm_pres_par > par0, '${key} ${pi} on ${workers}: the keys were read on the caller'
					}
				}
			}
		}
		g_fm_pres_par_off = false
		g_fused_workers = 4
		prog := fmpres_head(pd, key, false) + '  [\$count \$all]]'
		walk := fmpres_eval(prog, true)
		fused := fmpres_eval(prog, false)
		assert walk.contains('CXERMAP-DUPKEY'), '${key}: the walker did not refuse the key: ${walk.limit(200)}'
		assert walk == fused, '${key} dup on 4: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
	}
}
