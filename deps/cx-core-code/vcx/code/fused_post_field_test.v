module code

import os

// fused_post_field_test.v — cx-core-code#309 piece 108 (post_field; cx pivots TPC-H q03, cx build
// --native): a grouping whose [order-by] reads a field of a name bound after the group-by to
// [$map:get M $key] of a record map the fused map pass built —
//
//   [group-by $l.l_orderkey] [= $o [$map:get $open $key]] [= $revenue [$sum $group/rev]]
//   [order-by ($revenue desc, $o.o_orderdate)] [limit 10]
//   [yield {l_orderkey: $key, revenue: $revenue, o_orderdate: $o.o_orderdate, …}]
//
// made a record for EVERY group (piece 84's post_late stood down for an [order-by] that reads the
// binding) and evaluated $o.o_orderdate under an env a group: fa_post_eval 80 of the caller's 237
// samples of q03's query window (box-1-cea50, column-engine-a/next-r52, box-1 arm64). The order
// key's cell is now read from the map's list by the group's row (a text or an int column with no
// null), and the records are made for the groups the answer keeps (fa_post_late). Bars: the
// walker's bytes on 0, 1 and 4 workers, keys close together and far apart, on and off
// (g_fa_post_field_off); g_fa_post_field counts the groupings whose order keys were read so —
// not for a key the map misses, a field the records lack, a deeper path or a [where] after the
// group-by.

fn fpf_key(j int) int {
	return (j / 4) * 32 + j % 4 + 1
}

fn fpf_csv(rows int) string {
	mut sb := []string{cap: rows + 1}
	sb << 'ok,fk,p,t,st,d'
	mut x := u64(309108)
	for i in 0 .. rows {
		mut r := []u64{len: 4}
		for j in 0 .. 4 {
			x = x * 6364136223846793005 + 1442695040888963407
			r[j] = x >> 33
		}
		ok := fpf_key(i)
		fk := fpf_key(int(r[0] % u64(rows / 6)) * 5)
		st := if r[1] % 2 == 0 { 'F' } else { 'O' }
		sb << '${ok},${fk},${r[2] % 9000 + 100},${r[3] % 7 + 10},${st},1995-${r[2] % 12 + 1:02}-${r[3] % 28 + 1:02}'
	}
	return sb.join('\n') + '\n'
}

fn fpf_eval(prog string, walker bool) string {
	g_fused_force_off = walker
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fpf_head(p string, key string) string {
	return "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/csv' as=csv]\n[?lib 'cx-stdlib/map' as=map]\n[?let [= \$r0 [\$csv:rows [\$io:open '${p}' \"r\"]]]\n      [= \$o [?for [in \$r \$r0] [yield {ok: [cast \$r.ok :int], wk: [* [cast \$r.ok :int] 1000000], ok2: [cast \$r.fk :int], wk2: [* [cast \$r.fk :int] 1000000], p: [cast \$r.p :int], t: [cast \$r.t :int], st: \$r.st, d: \$r.d}]]]\n      [= \$open [?for-map [in \$x \$o] [where [= \$x.st \"F\"]] [yield-map \$x.${key} \$x]]]\n      [= \$all [?for-map [in \$x \$o] [yield-map \$x.${key} \$x]]]\n"
}

fn test_an_order_key_that_is_a_field_of_a_record_binding_is_read_from_the_maps_rows() {
	dir := os.join_path(os.temp_dir(), 'cx-fused-post-field-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
		g_fused_workers = 0
		g_fa_post_field_off = false
	}
	p := os.join_path(dir, 'o.csv')
	os.write_file(p, fpf_csv(60000)) or { panic(err) }
	caps_set_all()
	effects_trace_disable()
	// [0] the program, [1] 'field' when the order keys are read from the map's rows
	progs := {
		// q03: a sum descending, then the order's date; ten rows
		'q03':    ['[?to-array [?for [in \$c \$o] [where [> \$c.p 2000]] [where [\$present [\$map:get \$open \$c.KEY2]]] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [= \$s [\$sum \$group/rev]] [order-by \$s desc \$r.d] [limit 10] [yield {k: \$key, s: \$s, d: \$r.d, t: \$r.t}]]]', 'field']
		// the text field alone, descending, every group kept
		'text':   ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$r.d desc \$key] [yield {k: \$key, n: \$count, d: \$r.d}]]]', 'field']
		// an int field and a dictionary text field, the record itself a field of the answer
		'int':    ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [= \$s [\$sum \$group/rev]] [order-by \$r.t desc \$r.st \$s \$key] [limit 9] [yield {k: \$key, s: \$s, r: \$r}]]]', 'field']
		// two bindings, a field of each
		'two':    ['[?to-array [?for [in \$c \$o] [where [\$present [\$map:get \$open \$c.KEY2]]] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [= \$q [\$map:get \$all \$key]] [order-by \$q.p desc \$r.d \$key] [limit 12] [yield {k: \$key, n: \$count, p: \$q.p, d: \$r.d}]]]', 'field']
		// a key the map does not hold: the walker's absence, as before
		'miss':   ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$open \$key]] [order-by \$r.d \$key] [limit 5] [yield {k: \$key, n: \$count, st: \$r.st}]]]', '']
		// a field the records lack, and a deeper path: evaluated for every group, as before
		'lack':   ['[?to-array [?for [in \$c \$o] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$r.zz \$key] [limit 5] [yield {k: \$key, n: \$count, st: \$r.st}]]]', '']
		'deep':   ['[?to-array [?for [in \$c \$o] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$r.d.a desc \$key] [limit 5] [yield {k: \$key, n: \$count, st: \$r.st}]]]', '']
		// the record itself a field of the answer, a text order key
		'whole':  ['[?to-array [?for [in \$c \$o] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [order-by \$r.d \$key] [limit 5] [yield {k: \$key, r: \$r, n: \$count}]]]', 'field']
		// a [where] after the group-by beside the order
		'having': ['[?to-array [?for [in \$c \$o] [= \$rev \$c.p] [group-by \$c.KEY2] [= \$r [\$map:get \$all \$key]] [= \$s [\$sum \$group/rev]] [where [> \$s 9000]] [order-by \$r.d desc \$key] [limit 8] [yield {k: \$key, s: \$s, d: \$r.d}]]]', '']
	}
	for key in ['ok', 'wk'] {
		head := fpf_head(p, key)
		for name, q in progs {
			prog := head + '  ' + q[0].replace('KEY', key) + ']'
			walk := fpf_eval(prog, true)
			if name !in ['miss', 'lack', 'deep'] {
				assert !walk.starts_with('ERR ') && !walk.contains('CXER'), '${key} ${name}: ${walk.limit(200)}'
			}
			for off in [false, true] {
				g_fa_post_field_off = off
				for workers in [0, 1, 4] {
					g_fused_workers = workers
					before := g_fa_post_field
					late := g_fa_post_late
					fused := fpf_eval(prog, false)
					assert walk == fused, '${key} ${name} on ${workers} field off ${off}: the fused answer ${fused.limit(160)} differs from the walker\'s ${walk.limit(160)}'
					if q[1] == 'field' && !off {
						assert g_fa_post_field > before, '${key} ${name} on ${workers}: the order key was evaluated a group'
						assert g_fa_post_late > late, '${key} ${name} on ${workers}: every group\'s record was made'
					} else {
						assert g_fa_post_field == before, '${key} ${name} on ${workers} field off ${off}: the order key was read from the rows'
					}
				}
			}
		}
	}
}
