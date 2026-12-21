module code

import os

// fused_map_rec_lazy_test.v — cx-core-code#309 (cx pivots TPC-H q03 and q10, cx build --native): a
// [?for-map] over a record list whose key is an int field and whose value is the row's own record
// is a LAZY map with a presence table and its record source beside it (fm_pres_of, FmRec,
// fl_pre_put_rec_pres): a later kernel's [$present [$map:get M K]] reads the table, its
// [$map:get M K].F a field's table made from the columns, and a grouping's [= $r [$map:get M $key]]
// each group's record by the key's row (fa_post_eval, fm_rec_row) — no record, entry or index of
// the map is made until another read needs the entries. Any other read (a [$map:get] by the
// walker, the keys, the map itself) answers what the eager map answers, a key the map does not
// hold under a grouping's binding is the walker's absence, and a key two kept rows hold is the
// walker's to refuse (CXERMAP-DUPKEY).
//
// TPC-H q03 at SF1 on box-p (cell box-p-cea19, core 56f03b2b, 1 ms samples): its
//
//   [= $open [?for-map [in $o $orders] [where [< $o.o_orderdate "1995-03-15"]] [where [$present [$map:get $building $o.o_custkey]]] [yield-map $o.o_orderkey $o]]]
//
// made 147,000 records and entries on the caller's thread (fm_entries 11 ms, fm_keys_distinct 2,
// cx__mk_map_node 2 of the query's 30); q10's [= $cust [?for-map [in $c $customer] [yield-map
// $c.c_custkey $c]]] 150,000 of seven fields (fm_entries 10 of 52), and its [= $c [$map:get $cust
// $key]] was the walker's call for each of 37,967 groups (fa_post_eval 10).

fn fmrl_key(j int) int {
	return (j / 4) * 32 + j % 4 + 1
}

fn fmrl_csv(rows int, dup bool) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,p,t,st,d'
	mut x := u64(309023)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		// ok: q03's order keys, four of each 32 values used; fk: another row's key (a line's order)
		ok := if dup && i == rows - 7 { 1 } else { fmrl_key(i) }
		fk := fmrl_key(int(r[0] % u64(rows / 6)) * 5)
		st := if r[1] % 2 == 0 { 'F' } else { 'O' }
		sb << '${ok},${fk},${r[2] % 9000 + 100},${r[3] % 7 + 10},${st},1995-${r[2] % 12 + 1:02}-${r[3] % 28 + 1:02}'
	}
	return sb.join('\n') + '\n'
}

fn fmrl_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fmrl_head(p string, key string, kept bool) string {
	f := if kept { '      [= \$open [?for-map [in \$x \$o] [where [= \$x.st "F"]] [yield-map \$x.${key} \$x]]]\n      [= \$q4 [?for-map [in \$x \$o] [where [= \$x.st "F"]] [yield-map \$x.${key} \$x.${key}2]]]\n' } else { '' }
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], ok2: [cast \$r.fk :int], wk2: [* [cast \$r.fk :int] 1000000], p: [cast \$r.p :int], t: [cast \$r.t :int], st: \$r.st, d: \$r.d}]]]\n" + f + "      [= \$all [?for-map [in \$x \$o] [yield-map \$x.${key} \$x]]]\n"
}

fn test_a_for_map_of_an_int_key_to_its_record_is_a_lazy_map() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-rec-lazy-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmrl_csv(60000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// the reads that make no entry of the map: [0] the program, [1] whether a grouping's binding
	// reads its records (g_fa_post_gets)
	lazy := {
		// q03: the lines of open orders by order, each group's order record, ordered by one of its fields
		'q03':     ['[?to-array [?for [in \$c \$o] [where [> \$c.p 2000]] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc \$r.d] [limit 10] [yield {k: \$key, s: \$s, d: \$r.d, t: \$r.t}]]]', 'get']
		// q10: the group key a lookup's value, the record of every group, a small limit
		'q10':     ['[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$q4 \$c.KEY2]]] [= \$rev \$c.p] [group-by [\$map:get \$q4 \$c.KEY2]] [= \$r [\$map:get \$all \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc] [limit 20] [yield {k: \$key, s: \$s, t: \$r.t, st: \$r.st, d: \$r.d, p: \$r.p}]]]', 'get']
		'every':   ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$key] [yield {k: \$key, n: \$count, s: [\$sum \$group/rev], st: \$r.st}]]]', 'get']
		'present': ['[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]', '']
		'not':     ['[?to-array [?for [in \$c \$o] [where [not [\$present [\$map:get \$open \$c.KEY2]]]] [= \$q \$c.p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]', '']
	}
	// other reads of the map: the eager map's answers
	other := {
		'count':  '[\$count \$open]'
		'get':    '[?to-array [?for [in \$k [1, 2, 3, 4, 5, 33, 34, 9000, 479969, 479972, 479973]] [yield [\$map:get \$open \$k]]]]'
		'keys':   '[?to-array [?for [in \$k [\$map:keys \$open]] [where [< \$k 200]] [yield \$k]]]'
		'field':  '[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$q [\$map:get \$open \$c.KEY2].p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]'
		// a group whose key the map does not hold: the walker's absence under the binding
		'miss':   '[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [order-by \$key] [limit 5] [yield {k: \$key, n: \$count, st: \$r.st}]]]'
		// a read of the entries after a lazy read of the records, and before one
		'both':   '[?do [\$count [?to-array [?for [in \$c \$o] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [yield {k: \$key, st: \$r.st}]]]] [?to-array [?for [in \$k [1, 2, 3, 33, 34]] [yield [\$map:get \$all \$k]]]]]'
		'forced': '[?do [\$map:get \$all 1] [?to-array [?for [in \$c \$o] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$key] [limit 7] [yield {k: \$key, n: \$count, d: \$r.d}]]]]'
	}
	// ok: keys close together (a table of one state a key value); wk: keys 32,000,000 apart (a hash)
	for key in ['ok', 'wk'] {
		head := fmrl_head(p, key, true)
		for workers in [0, 1, 4] {
			g_fused_workers = workers
			for name, q in lazy {
				prog := head + '  ' + q[0].replace('KEY', key) + ']'
				walk := fmrl_eval(prog, true)
				before := g_fm_rec_lazy
				made := g_fm_lazy_entries
				gets := g_fa_post_gets
				fused := fmrl_eval(prog, false)
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
				assert walk == fused, '${key} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
				assert g_fm_rec_lazy >= before + 2, '${key} ${name} on ${workers}: the record maps were not lazy maps'
				// q10's \$q4 is a map of int values: its [\$present] probe reads a value table's map
				// through its entries (sp_probe_of), as before — the record maps' entries are not what moves
				if name != 'q10' {
					assert g_fm_lazy_entries == made, '${key} ${name} on ${workers}: a lazy map\'s entries were made (${g_fm_lazy_entries - made})'
				}
				if q[1] == 'get' {
					assert g_fa_post_gets > gets, '${key} ${name} on ${workers}: the grouping\'s binding did not read the records from the columns'
				}
			}
			for name, q in other {
				prog := head + '  ' + q.replace('KEY', key) + ']'
				walk := fmrl_eval(prog, true)
				fused := fmrl_eval(prog, false)
				if name != 'miss' {
					assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
				}
				assert walk == fused, '${key} ${name} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			}
		}
	}
}

fn test_a_record_key_two_kept_rows_hold_is_the_walkers_refusal() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-map-rec-lazy-dup-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmrl_csv(60000, true)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	for key in ['ok', 'wk'] {
		for workers in [0, 4] {
			g_fused_workers = workers
			prog := fmrl_head(p, key, false) + '  [\$count \$all]]'
			walk := fmrl_eval(prog, true)
			before := g_fm_rec_lazy
			fused := fmrl_eval(prog, false)
			assert walk.contains('CXERMAP-DUPKEY'), '${key}: the walker did not refuse the key: ${walk.limit(200)}'
			assert walk == fused, '${key} on ${workers}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
			assert g_fm_rec_lazy == before, '${key} on ${workers}: a lazy record map was kept for a map the walker refuses'
		}
	}
}

// cx-core-code#309 piece 84 (post_late): a name bound after the group-by to [$map:get M $key] of
// a record map, read by no [where] after the group-by and no [order-by], has each group's key
// looked up in M (a key M does not hold is the walker's, as before) and its record made only for
// the groups the answer keeps. q10's [= $c [$map:get $cust $key]] made a customer record for each
// of its ~38,000 groups before its [order-by] [limit 20]: in q10's query window (cell box-p-cea34,
// cx build --native, box-p arm64) fa_post_eval was 73 of the caller's ~135 samples of $ans,
// cx.Column.struct_row 25 of them. The walker's bytes on 0, 1 and 4 workers, late on and off
// (g_fa_post_late_off); g_fa_post_late counts the groupings whose records were made late — also
// when an [order-by] reads one field of the record (q03's $r.d: piece 108), and not when off.
fn test_a_record_binding_read_by_the_yield_alone_is_made_for_the_kept_groups() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-post-late-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_post_late_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmrl_csv(60000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// [0] the program, [1] 'late' when the records are made for the kept groups alone
	progs := {
		'q10':   ['[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$q4 \$c.KEY2]]] [= \$rev \$c.p] [group-by [\$map:get \$q4 \$c.KEY2]] [= \$r [\$map:get \$all \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc] [limit 20] [yield {k: \$key, s: \$s, t: \$r.t, st: \$r.st, d: \$r.d, p: \$r.p}]]]', 'late']
		// the record itself a field of the answer
		'whole': ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc \$key] [limit 9] [yield {k: \$key, s: \$s, r: \$r}]]]', 'late']
		// no limit: every group kept
		'every': ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$key] [yield {k: \$key, n: \$count, s: [\$sum \$group/rev], st: \$r.st}]]]', 'late']
		// q03: the [order-by] reads one field of the record — its cell read from the map's rows
		// (piece 108, fused_post_field_test.v), the records late all the same
		'q03':   ['[?to-array [?for [in \$c \$o] [where [> \$c.p 2000]] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc \$r.d] [limit 10] [yield {k: \$key, s: \$s, d: \$r.d, t: \$r.t}]]]', 'late']
		// a group whose key the map does not hold, dropped by the limit: the walker's, as before
		'miss':  ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [order-by \$key] [limit 5] [yield {k: \$key, n: \$count, st: \$r.st}]]]', '']
	}
	for key in ['ok', 'wk'] {
		head := fmrl_head(p, key, true)
		for name, q in progs {
			prog := head + '  ' + q[0].replace('KEY', key) + ']'
			walk := fmrl_eval(prog, true)
			if name != 'miss' {
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
			}
			for off in [false, true] {
				g_fa_post_late_off = off
				for workers in [0, 1, 4] {
					g_fused_workers = workers
					before := g_fa_post_late
					fused := fmrl_eval(prog, false)
					assert walk == fused, '${key} ${name} on ${workers} late off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
					if q[1] == 'late' && !off {
						assert g_fa_post_late > before, '${key} ${name} on ${workers}: every group\'s record was made'
					} else {
						assert g_fa_post_late == before, '${key} ${name} on ${workers} late off ${off}: the records were made late'
					}
				}
			}
		}
	}
}

// cx-core-code#309 piece 85 (rec_place_fast): a record map's key slots are placed with the slot
// table's empty marks set by one memset, the keys and rows written where they are placed (no
// zero fill), the key read at the column's width and every index unchecked. q10's $cust (150,000
// customers, a 262,144-slot table): fm_rec_place 39 of the caller's ~135 samples of $ans in q10's
// query window (cell box-p-cea34, cx build --native, box-p arm64), 15 of them V's element-at-a-time
// fill of the -1 marks. Keys close together and 32,000,000 apart, a subset of the rows (a
// [where] before the map) and every row: the walker's bytes on 0 and 4 workers, fast on and off
// (g_fm_rec_place_fast_off); g_fm_rec_place_fast counts the maps placed so, and not off.
fn test_a_record_map_places_its_keys_without_an_element_fill() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-rec-place-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fm_rec_place_fast_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fmrl_csv(60000, false)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	progs := [
		'[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$q4 \$c.KEY2]]] [= \$rev \$c.p] [group-by [\$map:get \$q4 \$c.KEY2]] [= \$r [\$map:get \$all \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc] [limit 20] [yield {k: \$key, s: \$s, t: \$r.t, st: \$r.st, d: \$r.d, p: \$r.p}]]]',
		'[?to-array [?for [in \$c \$o] [where [> \$c.p 2000]] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc \$r.d] [limit 10] [yield {k: \$key, s: \$s, d: \$r.d, t: \$r.t}]]]',
		'[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [order-by \$key] [limit 5] [yield {k: \$key, n: \$count, st: \$r.st}]]]',
		'[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$q [\$map:get \$open \$c.KEY2].p] [group-by \$c.t] [order-by \$key] [yield {t: \$key, n: \$count, s: [\$sum \$group/q]}]]]',
	]
	for key in ['ok', 'wk'] {
		head := fmrl_head(p, key, true)
		for pi, q in progs {
			prog := head + '  ' + q.replace('KEY', key) + ']'
			walk := fmrl_eval(prog, true)
			for off in [false, true] {
				g_fm_rec_place_fast_off = off
				for workers in [0, 4] {
					g_fused_workers = workers
					before := g_fm_rec_place_fast
					keys0 := g_fm_rec_keys
					fused := fmrl_eval(prog, false)
					assert walk == fused, '${key} prog ${pi} on ${workers} fast off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
					if off {
						assert g_fm_rec_place_fast == before, '${key} prog ${pi} on ${workers}: fast off, yet a map was placed fast'
					} else if g_fm_rec_keys > keys0 {
						assert g_fm_rec_place_fast > before, '${key} prog ${pi} on ${workers}: a record map was placed with the element fill'
					}
				}
			}
		}
	}
}
